import CoreLocation
import MapboxMaps
import XCTest
@testable import Waypoint

/// The transit route's layers on a real map, through a style reload, one itinerary after another
/// and the end of the trip; and the watch that sets the map up when its events are lost.
@MainActor
final class MapboxTransitLifecycleTests: XCTestCase {
    private static let style = #"{"version":8,"sources":{},"layers":[{"id":"bottom","type":"slot"},{"id":"middle","type":"slot"},{"id":"top","type":"slot"}]}"#
    private var window: UIWindow?
    override func tearDown() async throws { window?.isHidden = true; window = nil }

    private func wait(_ seconds: Double = 15, until done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    }

    private func mapWithStyle() async throws -> MapboxMap {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let view = MapView(frame: CGRect(x: 0, y: 0, width: 402, height: 600), mapInitOptions: MapInitOptions(styleURI: nil))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.rootViewController?.view.addSubview(view)
        window.isHidden = false
        self.window = window
        try await load(on: view.mapboxMap)
        return view.mapboxMap
    }

    private func load(on map: MapboxMap) async throws {
        var result: (any Error)??
        map.load(mapStyle: MapStyle(json: Self.style)) { result = .some($0) }
        try await wait { result != nil }
        if let error = try XCTUnwrap(result, "the style never loaded") { throw error }
    }

    private var layerIDs: [String] { MapboxTransitRouteLayers.layers(isDark: false).compactMap { $0["id"] as? String } }

    private func present(on map: MapboxMap) -> [String] { layerIDs.filter { map.layerExists(withId: $0) } }

    private func content(_ progress: Int? = nil, isDark: Bool = false, transfer: String? = nil) -> TransitRouteContent {
        var route = Self.route
        if let transfer { route = Self.changing(route, to: transfer) }
        return TransitRouteContent(route: route, progress: progress, isDark: isDark)
    }

    private static let route = DebugTrips.Transit.route()

    /// The same trip changing to another line, so to another "Q ▸ …" picture.
    private static func changing(_ route: RouteOption, to line: String) -> RouteOption {
        var steps = route.transitSteps
        let old = steps[1]
        steps[1] = TransitStep(lineName: line, lineShortName: line, vehicle: old.vehicle, departureStop: old.departureStop, arrivalStop: old.arrivalStop,
                               numStops: old.numStops, headsign: old.headsign, color: "#0039a6", departureCoordinate: old.departureCoordinate)
        var copy = RouteOption(coordinates: route.coordinates, travelTime: route.travelTime, distanceMeters: route.distanceMeters, summary: line, transitSteps: steps)
        copy.transitSegments = route.transitSegments
        copy.transitStationDots = route.transitStationDots
        copy.transitLegs = route.transitLegs
        return copy
    }

    func testMapboxTakesEveryLayerAndTheEndOfTheTripLeavesNothing() async throws {
        let map = try await mapWithStyle()
        let layers = MapboxTransitRouteLayers()
        layers.install(on: map)
        for isDark in [false, true] {
            layers.set(content(isDark: isDark))
            XCTAssertEqual(present(on: map), layerIDs, "dark: \(isDark)")
        }
        let sources = MapboxTransitRouteLayers.sources(content()).map(\.0)
        XCTAssertTrue(sources.allSatisfy { map.sourceExists(withId: $0) })
        XCTAssertEqual(layers.transferImages.count, 1)
        let picture = try XCTUnwrap(layers.transferImages.first)
        XCTAssertTrue(map.imageExists(withId: picture))
        // The trip moving on only sends new data.
        layers.set(content(40, isDark: true))
        XCTAssertEqual(present(on: map), layerIDs)

        layers.set(TransitRouteContent())
        XCTAssertEqual(present(on: map), [])
        XCTAssertFalse(sources.contains { map.sourceExists(withId: $0) })
        XCTAssertFalse(map.imageExists(withId: picture))
        XCTAssertTrue(layers.transferImages.isEmpty)
    }

    func testAStyleReloadDrawsTheTripAgain() async throws {
        let map = try await mapWithStyle()
        let layers = MapboxTransitRouteLayers()
        layers.install(on: map)
        layers.set(content())
        let picture = try XCTUnwrap(layers.transferImages.first)
        for _ in 0..<2 {
            try await load(on: map)
            try await wait { present(on: map) == layerIDs }
            XCTAssertEqual(present(on: map), layerIDs)
            XCTAssertTrue(map.imageExists(withId: picture))
            XCTAssertEqual(layers.transferImages, [picture])
        }
        // Ended while nothing was drawn: a later style stays clean.
        layers.set(TransitRouteContent())
        try await load(on: map)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(present(on: map), [])
    }

    func testATripSetBeforeTheStyleIsDrawnOnceItLoads() async throws {
        let map = MapView(frame: CGRect(x: 0, y: 0, width: 402, height: 600), mapInitOptions: MapInitOptions(styleURI: nil))
        let layers = MapboxTransitRouteLayers()
        layers.set(content())
        layers.install(on: map.mapboxMap)
        try await load(on: map.mapboxMap)
        try await wait { present(on: map.mapboxMap) == layerIDs }
        XCTAssertEqual(present(on: map.mapboxMap), layerIDs)
    }

    func testOneItineraryAfterAnotherKeepsOnlyItsOwnChangeOfTrains() async throws {
        let map = try await mapWithStyle()
        let layers = MapboxTransitRouteLayers()
        layers.install(on: map)
        var seen: Set<String> = []
        for line in ["A", "C", "E", "A"] {
            layers.set(content(transfer: line))
            XCTAssertEqual(layers.transferImages.count, 1, line)
            seen.formUnion(layers.transferImages)
            XCTAssertEqual(seen.filter { map.imageExists(withId: $0) }, layers.transferImages, line)
        }
        XCTAssertEqual(seen.count, 3, "three different pictures came and went: \(seen)")
    }

    // MARK: The load watch

    func testRescuesAMapWhoseEventsWereAllLost() async throws {
        let watch = MapLoadWatch(interval: .milliseconds(20))
        var isUp = false, rescues = 0
        // Armed by the map appearing; `styleLoaded()` is never called.
        watch.watch(isReady: { isUp }, rescue: { rescues += 1; watch.finish() })
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(rescues, 0, "the style isn't up yet")
        XCTAssertTrue(watch.isWatching)
        isUp = true
        try await wait(3) { rescues > 0 }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(rescues, 1)
        XCTAssertFalse(watch.isWaiting)
        XCTAssertFalse(watch.isWatching)
        watch.watch(isReady: { true }, rescue: { rescues += 1 })
        XCTAssertFalse(watch.isWatching, "set up: nothing to watch for")
        watch.styleLoaded()
        watch.watch(isReady: { true }, rescue: { rescues += 1 })
        try await wait(3) { rescues > 1 }
        XCTAssertEqual(rescues, 2, "another style owes its own setup")
    }

    func testAMapThatLoadedIsNotRescued() async throws {
        let watch = MapLoadWatch(interval: .milliseconds(20))
        var rescues = 0
        watch.watch(isReady: { true }, rescue: { rescues += 1 })
        watch.finish()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(rescues, 0)
    }

    func testLeavingTheScreenBeforeTheStyleIsReadyLetsGoOfEverything() async throws {
        final class Held {}
        var held: Held? = Held()
        weak var still = held
        var watch: MapLoadWatch? = MapLoadWatch(interval: .milliseconds(20))
        weak var watchStill = watch
        // As the map's own closures do: they hold the view, whose state holds the watch.
        watch?.watch(isReady: { [held, watch] in _ = (held, watch); return false }, rescue: { XCTFail("never ready") })
        held = nil
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertNotNil(still, "watching")
        watch?.cancel()
        XCTAssertEqual(watch?.isWatching, false)
        XCTAssertEqual(watch?.isWaiting, true, "coming back on screen watches again")
        watch = nil
        try await wait(3) { still == nil && watchStill == nil }
        XCTAssertNil(still)
        XCTAssertNil(watchStill)
    }

    func testComingBackOnScreenWatchesAgain() async throws {
        let watch = MapLoadWatch(interval: .milliseconds(20))
        var first = 0, second = 0
        watch.watch(isReady: { true }, rescue: { first += 1 })
        watch.cancel()
        watch.watch(isReady: { true }, rescue: { second += 1; watch.finish() })
        try await wait(3) { second > 0 }
        XCTAssertEqual(first, 0)
        XCTAssertEqual(second, 1)
    }
}
