import CoreLocation
import XCTest
@testable import Waypoint

/// Per-fix route work that was redone for nothing: the speed-limit prefetch in the last 2 km,
/// the drawable route pieces nothing drew, and point-by-point comparisons of an unchanged line.
@MainActor
final class RouteWorkPerFixTests: XCTestCase {
    override func setUp() {
        super.setUp()
        CountingURLProtocol.reset()
    }

    override func tearDown() {
        CountingURLProtocol.reset()
        super.tearDown()
    }

    // MARK: - Speed-limit prefetch (A1)

    func testPrefetchIsDueOnlyOutsideThePulledStretch() {
        let now = Date()
        // Nothing pulled yet.
        XCTAssertTrue(SpeedLimitService.prefetchDue(metresRemaining: 40_000, validUntil: nil, coversDestination: false,
                                                    retryAt: .distantPast, now: now))
        // 15 km pulled from 40 km out: inside it until 2 km before its end.
        XCTAssertFalse(SpeedLimitService.prefetchDue(metresRemaining: 30_000, validUntil: 25_000, coversDestination: false,
                                                     retryAt: .distantPast, now: now))
        XCTAssertTrue(SpeedLimitService.prefetchDue(metresRemaining: 26_900, validUntil: 25_000, coversDestination: false,
                                                    retryAt: .distantPast, now: now))
        // The last stretch reaches the destination: never again on this geometry, however close.
        for metres in stride(from: 2_000.0, through: 0, by: -100) {
            XCTAssertFalse(SpeedLimitService.prefetchDue(metresRemaining: metres, validUntil: -13_000,
                                                         coversDestination: true, retryAt: .distantPast, now: now))
        }
        // An empty answer's wait.
        XCTAssertFalse(SpeedLimitService.prefetchDue(metresRemaining: 1_000, validUntil: nil, coversDestination: false,
                                                     retryAt: now.addingTimeInterval(10), now: now))
    }

    /// The bug: `max(0, …)` held the stretch's end at 0 m, so `metresRemaining > 0 + 2_000` was
    /// false for the whole last 2 km and every fix asked again. Unclamped, a short stretch
    /// keeps its real (negative) end.
    func testUnclampedEndKeepsTheLastStretchCovered() {
        XCTAssertFalse(SpeedLimitService.prefetchDue(metresRemaining: 1_500, validUntil: 1_500 - 15_000,
                                                     coversDestination: false, retryAt: .distantPast, now: Date()))
    }

    func testRetryWaitGrowsAndIsCapped() {
        XCTAssertEqual(SpeedLimitService.prefetchRetryDelay(afterFailures: 0), 30)
        XCTAssertEqual(SpeedLimitService.prefetchRetryDelay(afterFailures: 1), 60)
        XCTAssertEqual(SpeedLimitService.prefetchRetryDelay(afterFailures: 3), 240)
        XCTAssertEqual(SpeedLimitService.prefetchRetryDelay(afterFailures: 10), 300)
    }

    /// A drive shorter than 2 km (or the final 2 km of any drive): one prefetch, not one a fix.
    func testShortRoutePrefetchesOnceWhenAnswered() async throws {
        CountingURLProtocol.handler = { _ in (200, Self.overpassResponse) }
        let service = Self.service()
        let road = Self.freshRoad()
        service.prefetch(along: road, metresRemaining: 1_800, geometryRevision: 1)
        try await Self.settle()
        XCTAssertEqual(service.prefetchesStarted, 1)
        var evaluated = 0
        for metres in stride(from: 1_790.0, through: 0, by: -10) {
            service.prefetch(along: { evaluated += 1; return road }(), metresRemaining: metres, geometryRevision: 1)
        }
        try await Self.settle()
        XCTAssertEqual(service.prefetchesStarted, 1, "The table reaches the destination: nothing left to pull")
        XCTAssertEqual(evaluated, 0, "The route slice isn't even built when no prefetch is due")
    }

    /// Nothing known (no signal, an unmapped road): waits, instead of a request a fix.
    func testEmptyAnswerNearTheEndBacksOff() async throws {
        CountingURLProtocol.handler = { _ in (500, Data()) }
        let service = Self.service()
        let road = Self.freshRoad()
        service.prefetch(along: road, metresRemaining: 1_500, geometryRevision: 1)
        try await Self.settle()
        for metres in stride(from: 1_490.0, through: 0, by: -10) {
            service.prefetch(along: road, metresRemaining: metres, geometryRevision: 1)
        }
        try await Self.settle()
        XCTAssertEqual(service.prefetchesStarted, 1)
    }

    /// A new route line (reroute, a swap onto the map's roads) is prefetched afresh.
    func testNewGeometryRevisionPrefetchesAgain() async throws {
        CountingURLProtocol.handler = { _ in (200, Self.overpassResponse) }
        let service = Self.service()
        let road = Self.freshRoad()
        service.prefetch(along: road, metresRemaining: 1_800, geometryRevision: 1)
        try await Self.settle()
        service.prefetch(along: road, metresRemaining: 1_700, geometryRevision: 1)
        service.prefetch(along: road, metresRemaining: 1_700, geometryRevision: 2)
        try await Self.settle()
        XCTAssertEqual(service.prefetchesStarted, 2)
    }

    // MARK: - Drawable segments (A2)

    func testDrivingSkipsDrawableSegmentsAsItMoves() {
        let route = Self.route()
        let model = NavigationViewModel()
        model.isWalking = false
        model.start(route: route, destinationName: "End", destinationCoordinate: route.coordinates.last!)
        XCTAssertTrue(model.drawsLiveRouteLine)
        for index in [3, 6, 9, 12, 15] {
            model.update(with: CLLocation(latitude: route.coordinates[index].latitude, longitude: route.coordinates[index].longitude))
            XCTAssertTrue(model.drawableSegments.isEmpty, "Nothing the map draws for a drive")
        }
    }

    func testWalkingAndTransitKeepTheirPieces() {
        let route = Self.route()
        let walk = NavigationViewModel()
        walk.isWalking = true
        walk.start(route: route, destinationName: "End", destinationCoordinate: route.coordinates.last!)
        walk.update(with: CLLocation(latitude: route.coordinates[5].latitude, longitude: route.coordinates[5].longitude))
        XCTAssertFalse(walk.drawsLiveRouteLine)
        XCTAssertFalse(walk.drawableSegments.isEmpty)

        var transit = route
        transit.transitSegments = [
            TransitSegment(coordinates: Array(route.coordinates[0..<10]), range: 0..<10, isWalk: true, lineLabel: nil,
                           providerColor: nil, isSubway: false),
            TransitSegment(coordinates: Array(route.coordinates[9..<20]), range: 10..<20, isWalk: false, lineLabel: "A",
                           providerColor: nil, isSubway: true),
        ]
        let ride = NavigationViewModel()
        ride.start(route: transit, destinationName: "End", destinationCoordinate: route.coordinates.last!)
        XCTAssertFalse(ride.drawsLiveRouteLine)
        XCTAssertFalse(ride.drawableSegments.isEmpty)
    }

    /// Switching a trip to walking (or back) hands the line over at once, not at the next 20 m.
    func testWalkingToggleRebuildsThePieces() {
        let route = Self.route()
        let model = NavigationViewModel()
        model.start(route: route, destinationName: "End", destinationCoordinate: route.coordinates.last!)
        XCTAssertTrue(model.drawableSegments.isEmpty)
        model.isWalking = true
        XCTAssertFalse(model.drawableSegments.isEmpty)
        model.isWalking = false
        XCTAssertTrue(model.drawableSegments.isEmpty)
    }

    // MARK: - The route ahead, sliced (O3)

    func testPathAheadSlicesFromTheCar() {
        let route = Self.route()
        let model = NavigationViewModel()
        model.start(route: route, destinationName: "End", destinationCoordinate: route.coordinates.last!)
        model.update(with: CLLocation(latitude: route.coordinates[5].latitude, longitude: route.coordinates[5].longitude))
        let index = model.progressIndex
        XCTAssertEqual(model.pathAhead(limit: 4).map(\.latitude), Array(route.coordinates[index..<index + 4]).map(\.latitude))
        XCTAssertEqual(model.pathAhead(limit: 4, behind: 2).first?.latitude, route.coordinates[index - 2].latitude)
        // Never past the end, and the same as the old copy-then-prefix for the phone's puck.
        XCTAssertEqual(model.pathAhead(limit: 64).map(\.latitude), Array(model.remainingCoordinates.prefix(64)).map(\.latitude))
        XCTAssertTrue(NavigationViewModel().pathAhead(limit: 64).isEmpty)
    }

    // MARK: - Geometry revision (A6)

    func testLiveRouteWithTheSameRevisionIsEqualWithoutComparingPoints() {
        let id = UUID()
        let line = Self.route().coordinates
        let a = MapboxLiveRoute(routeID: id, coordinates: line, spans: [], geometryRevision: 3)
        // Different points under the same revision can't happen; equal proves the points weren't walked.
        let b = MapboxLiveRoute(routeID: id, coordinates: Array(line.reversed()), spans: [], geometryRevision: 3)
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, MapboxLiveRoute(routeID: id, coordinates: line, spans: [], geometryRevision: 4))
        XCTAssertNotEqual(a, MapboxLiveRoute(routeID: UUID(), coordinates: line, spans: [], geometryRevision: 3))
    }

    /// Congestion changes without the line changing, and still has to redraw.
    func testCongestionChangeIsNotEqualUnderTheSameRevision() {
        let id = UUID()
        let line = Self.route().coordinates
        let plain = MapboxLiveRoute(routeID: id, coordinates: line, spans: [], geometryRevision: 3)
        let jammed = MapboxLiveRoute(routeID: id, coordinates: line, spans: [.init(start: 2, end: 6, level: .jam)],
                                     geometryRevision: 3)
        XCTAssertNotEqual(plain, jammed)
    }

    func testWithoutARevisionThePointsAreCompared() {
        let id = UUID()
        let line = Self.route().coordinates
        XCTAssertEqual(MapboxLiveRoute(routeID: id, coordinates: line, spans: []),
                       MapboxLiveRoute(routeID: id, coordinates: line, spans: []))
        XCTAssertNotEqual(MapboxLiveRoute(routeID: id, coordinates: line, spans: []),
                          MapboxLiveRoute(routeID: id, coordinates: Array(line.dropLast()), spans: []))
    }

    func testTrafficSignalsTakeANewRouteOnlyWhenItChanged() {
        let service = TrafficSignalService()
        let id = UUID()
        let line = Self.route().coordinates
        var built = 0
        service.setRoute(id: id, revision: 1, coordinates: { built += 1; return line }())
        XCTAssertEqual(service.routesSet, 1)
        for _ in 0..<5 { service.setRoute(id: id, revision: 1, coordinates: { built += 1; return line }()) }
        XCTAssertEqual(service.routesSet, 1)
        XCTAssertEqual(built, 1, "The same revision isn't even handed the line")
        // A new revision of the same line (say a cache rebuilt) is compared, and kept.
        service.setRoute(id: id, revision: 2, coordinates: line)
        XCTAssertEqual(service.routesSet, 1)
        // A new line.
        service.setRoute(id: id, revision: 3, coordinates: Array(line.dropLast()))
        XCTAssertEqual(service.routesSet, 2)
        service.setRoute(id: nil, coordinates: [])
        XCTAssertEqual(service.routesSet, 3)
    }

    func testCarDashboardLineIsSharedOnlyWhenItChanged() {
        let id = UUID()
        let line = Self.route().coordinates
        let route = MapboxLiveRoute(routeID: id, coordinates: line, spans: [], geometryRevision: 7)
        let key = CarPlayMapViewController.SharedRouteKey(id: id, revision: 7)
        XCTAssertFalse(CarPlayMapViewController.routeLineChanged(route, sharedKey: key, shared: line))
        // Cleared since (the trip ended on the Dashboard): shared again.
        XCTAssertTrue(CarPlayMapViewController.routeLineChanged(route, sharedKey: key, shared: []))
        // A new revision with a new line.
        let rerouted = MapboxLiveRoute(routeID: id, coordinates: Array(line.dropLast()), spans: [], geometryRevision: 8)
        XCTAssertTrue(CarPlayMapViewController.routeLineChanged(rerouted, sharedKey: key, shared: line))
        // No key yet: compared point for point.
        XCTAssertFalse(CarPlayMapViewController.routeLineChanged(route, sharedKey: nil, shared: line))
    }

    // MARK: - Helpers

    private static func route() -> RouteOption {
        let coordinates = (0..<20).map { CLLocationCoordinate2D(latitude: 40.7 + Double($0) * 0.001, longitude: -73.9) }
        return RouteOption(coordinates: coordinates, travelTime: 600, distanceMeters: 2_100, summary: "Test", transitSteps: [])
    }

    /// Outside the US (only Overpass is asked) and new every run, so no cached tile answers.
    private static func freshRoad() -> [CLLocationCoordinate2D] {
        let latitude = Double.random(in: 52...56)
        let longitude = Double.random(in: -110...(-100))
        return (0..<12).map { CLLocationCoordinate2D(latitude: latitude + Double($0) * 0.0005, longitude: longitude) }
    }

    private static func service() -> SpeedLimitService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CountingURLProtocol.self] + (configuration.protocolClasses ?? []).filter { $0 == BlockGoogleURLProtocol.self }
        return SpeedLimitService(session: URLSession(configuration: configuration), matchingToken: "")
    }

    private static func settle() async throws {
        try await Task.sleep(for: .milliseconds(700))
    }

    private static let overpassResponse = Data("""
    {"elements":[
      {"type":"way","tags":{"maxspeed":"45 mph"},
       "geometry":[{"lat":45.0,"lon":-105.0},{"lat":45.001,"lon":-105.0}]}
    ]}
    """.utf8)
}
