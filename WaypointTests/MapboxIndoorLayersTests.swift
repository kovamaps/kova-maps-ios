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
            let map = try await mounted(MapboxIndoorLayers(phase: phase, isDark: is3D, is3D: is3D))
            let ids = MapboxIndoorLayers.tapLayerIDs + MapboxIndoor.LayerSet.allCases.map(MapboxIndoor.floorplanLayerID)
                + ["waypoint-indoor-walls-a", "waypoint-indoor-walls-b", "waypoint-indoor-structure", "waypoint-indoor-block", "waypoint-indoor-room-walls"]
            for id in ids { XCTAssertTrue(map.layerExists(withId: id), id) }
            for image in MapboxIndoorLayers.images { XCTAssertTrue(map.imageExists(withId: image.id), image.id) }
            XCTAssertEqual(MapboxIndoorLayers.images.count, 12, "eleven badges and the gate plate")
        }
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

    private var window: UIWindow?
    override func tearDown() async throws { window?.isHidden = true; window = nil }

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
        return try XCTUnwrap(mapView(in: window)).mapboxMap
    }
}
