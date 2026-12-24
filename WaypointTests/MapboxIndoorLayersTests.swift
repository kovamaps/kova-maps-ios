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
        XCTAssertEqual(model.visibleFloorIDs, ["t4-1", "t5-1"])
        XCTAssertNil(model.selectedFloorDescription, "no description, no caption")
        model.pickedLevel = 2
        XCTAssertEqual(model.visibleFloorIDs, ["t4-2", "t5-1"])
        XCTAssertEqual(model.selectedLevel, 2)
        XCTAssertEqual(model.selectedFloorDescription, "Gates Level")
        XCTAssertFalse(model.phase.front)
        model.focus(at: t4.center, floors: [1])
        XCTAssertEqual(model.visibleFloorIDs, ["t4-1", "t5-1"], "a directory row's floor too")
        XCTAssertTrue(model.phase.front)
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
            for id in ids { XCTAssertTrue(map.layerExists(withId: id), id) }
            for image in MapboxIndoorLayers.images { XCTAssertTrue(map.imageExists(withId: image.id), image.id) }
            XCTAssertEqual(Set(MapboxIndoorLayers.images.map(\.id)).count, MapboxIndoorLayers.Kind.allCases.count + MapboxIndoorLayers.glyphs.count + 1,
                           "a badge of its own for every kind and glyph, and the gate plate")
            XCTAssertTrue(map.layerExists(withId: MapboxIndoorLayers.apronLayerID))
            XCTAssertTrue(map.layerExists(withId: MapboxIndoorLayers.farGateLayerID))
            XCTAssertEqual(try map.layer(withId: MapboxIndoorLayers.farGateLayerID, type: SymbolLayer.self).visibility,
                           .constant(is3D ? .none : .visible), "none over a trip or a route")
            XCTAssertFalse(MapboxIndoorLayers.tapLayerIDs.contains(MapboxIndoorLayers.farGateLayerID), "a tap from afar steps inside")
        }
    }

    /// The renderer's own pixels: each kind of room in Apple's night colour, a checkpoint over the
    /// concourse it stands in, and the way out past it a walkway.
    func testRoomsAreDrawnInApplesNightColours() async throws {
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
        let cases: [(properties: [String: String], colour: UInt32)] = [
            (["class": "corridor"], 0x8A97B2),
            (["class": "security", "shape_type": "area", "name": "Security"], 0xA77B94),
            (["class": "security", "shape_type": "area", "name": "SecurityZoneExit"], 0x8A97B2),
            (["class": "venue_services", "type": "restrooms"], 0x855FAF),
            (["class": "travel", "type": "airport_lounges", "shape_type": "occupant"], 0x5E6C88),
            (["class": "inaccessible"], 0x4B5465),
        ]
        // Listed first, the checkpoints would be painted over by a concourse in the order given.
        let features = cases.indices.map { room($0, cases[$0].properties) } + [1, 2].map { room($0, ["class": "corridor"]) }
        var phase = MapboxIndoorPhase()
        phase.show(["f1"], among: [])
        _ = try await mounted(MapboxIndoorLayers(phase: phase, isDark: true), features: features)
        let view = try XCTUnwrap(mapView)
        func colours() throws -> [UInt32] {
            let image = try XCTUnwrap(view.snapshot().cgImage)
            return try cases.indices.map { column in
                let point = view.mapboxMap.point(for: .init(latitude: 40.6428, longitude: Self.firstRoomWest + (Double(column) + 0.5) * Self.roomWidth))
                let scale = CGFloat(image.width) / view.bounds.width
                let pixel = try XCTUnwrap(image.cropping(to: CGRect(x: (point.x * scale).rounded(), y: (point.y * scale).rounded(), width: 1, height: 1)))
                var bytes = [UInt8](repeating: 0, count: 4)
                let context = try XCTUnwrap(CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                return UInt32(bytes[0]) << 16 | UInt32(bytes[1]) << 8 | UInt32(bytes[2])
            }
        }
        func matches(_ drawn: [UInt32]) -> [Bool] {
            zip(drawn, cases).map { a, b in [16, 8, 0].allSatisfy { abs(Int(a >> $0 & 0xFF) - Int(b.colour >> $0 & 0xFF)) <= 2 } }
        }
        let deadline = Date().addingTimeInterval(10)
        var drawn = try colours()
        while matches(drawn).contains(false), Date() < deadline {
            try await Task.sleep(for: .milliseconds(200))
            drawn = try colours()
        }
        for (index, isRight) in matches(drawn).enumerated() {
            XCTAssertTrue(isRight, "\(cases[index].properties): \(String(drawn[index], radix: 16)), not \(String(cases[index].colour, radix: 16))")
        }
    }

    /// Six rooms side by side within the narrowest screen.
    private static let roomWidth = 0.00015, firstRoomWest = -73.781 - 3 * roomWidth

    func testAnAirportsBadgesAreApples() {
        func hex(_ category: IndoorPOI.Category, _ isAirport: Bool = true) -> String {
            IndoorPlanLayers.hex(UIColor(IndoorPOIStyle.color(for: category, isAirport: isAirport)))
        }
        XCTAssertEqual(hex(.gate), "#CFA416")
        XCTAssertEqual(hex(.food), "#E06F17")
        XCTAssertEqual(hex(.lounge), hex(.food), "a lounge is orange")
        XCTAssertEqual(hex(.info), hex(.service), "information and a currency exchange are both grey")
        XCTAssertNotEqual(hex(.restroom), hex(.restroom, false), "a mall keeps its own")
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
            var feature = Feature(geometry: .point(Point(.init(latitude: 40.643, longitude: -73.781 + east * 0.0002))))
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

    private func mounted(_ layers: MapboxIndoorLayers, features: [Feature] = []) async throws -> MapboxMap {
        let view = MapboxMaps.Map(initialViewport: .camera(center: .init(latitude: 40.643, longitude: -73.781), zoom: 17.8)) {
            GeoJSONSource(id: MapboxIndoor.sourceID).data(.featureCollection(FeatureCollection(features: features)))
            layers.layers
        }
        .mapStyle(MapStyle(json: #"{"version":8,"sources":{},"layers":[{"id":"middle","type":"slot"},{"id":"top","type":"slot"}]}"#))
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
