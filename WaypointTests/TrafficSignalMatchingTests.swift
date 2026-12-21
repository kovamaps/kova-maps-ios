import CoreLocation
import XCTest
@testable import Waypoint

/// Traffic-signal matching: the area index has to give exactly the whole-line answer, a pure
/// reorder of the held areas mustn't match again, and a match that finishes after the route or
/// the areas moved on is dropped.
@MainActor
final class TrafficSignalMatchingTests: XCTestCase {
    // MARK: - Indexed match = brute force

    func testIndexedMatchEqualsWholeLineMatchOnACityGrid() {
        var rng = SeededGenerator(seed: 7)
        let route = Self.gridRoute(from: CLLocationCoordinate2D(latitude: 40.70, longitude: -74.00), blocks: 120, rng: &rng)
        let signals = Self.signals(around: route, count: 3_000, rng: &rng)
        assertSameAnswer(signals, route)
    }

    func testIndexedMatchEqualsWholeLineMatchAtHighLatitudeAndOnLongSegments() {
        var rng = SeededGenerator(seed: 11)
        // A long straight highway north of the Arctic Circle, with points kilometres apart, then
        // one 120 km diagonal (too long to file cell by cell).
        var route = (0..<40).map { CLLocationCoordinate2D(latitude: 67.0 + Double($0) * 0.02, longitude: 20.0 + Double($0) * 0.01) }
        route.append(CLLocationCoordinate2D(latitude: 68.5, longitude: 23.0))
        let signals = Self.signals(around: route, count: 2_000, rng: &rng)
        assertSameAnswer(signals, route)
    }

    /// Right at the 18 m line, the two can't disagree by rounding: they measure with one formula.
    func testDistancesWithinReachAreBitIdentical() {
        var rng = SeededGenerator(seed: 3)
        let route = Self.gridRoute(from: CLLocationCoordinate2D(latitude: 28.5, longitude: -81.4), blocks: 40, rng: &rng)
        let measure = RouteLineMeasure(route)
        let index = RouteSegmentIndex(route, reach: TrafficSignalService.onRouteMetres)
        for signal in Self.signals(around: route, count: 1_000, rng: &rng) {
            let whole = measure.match(signal.coordinate)?.metresOff ?? .infinity
            guard whole <= TrafficSignalService.onRouteMetres else { continue }
            XCTAssertEqual(index.metresOff(signal.coordinate), whole)
        }
    }

    func testFarAndDegenerateRoutesMatchNothing() {
        let index = RouteSegmentIndex([CLLocationCoordinate2D(latitude: 40, longitude: -74)], reach: 18)
        XCTAssertEqual(index.metresOff(CLLocationCoordinate2D(latitude: 40, longitude: -74)), .infinity)
        let line = RouteSegmentIndex([CLLocationCoordinate2D(latitude: 40, longitude: -74),
                                      CLLocationCoordinate2D(latitude: 40.01, longitude: -74)], reach: 18)
        XCTAssertEqual(line.metresOff(CLLocationCoordinate2D(latitude: 41, longitude: -74)), .infinity)
        XCTAssertLessThan(line.metresOff(CLLocationCoordinate2D(latitude: 40.005, longitude: -74.0001)), 18)
    }

    // MARK: - Reorder, dedup, staleness

    /// Driving back into an area already held only moves it up the eviction order.
    func testReorderingHeldAreasDoesNotMatchAgain() async throws {
        let service = TrafficSignalService()
        let route = Self.straightRoute()
        service.setRoute(id: UUID(), coordinates: route)
        let first = route[2], second = route[30]
        let firstKey = TrafficSignalService.tileKey(for: first), secondKey = TrafficSignalService.tileKey(for: second)
        XCTAssertNotEqual(firstKey, secondKey)
        service.remember([TrafficSignal(id: 1, latitude: first.latitude, longitude: first.longitude, kind: .light)], for: firstKey)
        service.remember([TrafficSignal(id: 2, latitude: second.latitude, longitude: second.longitude, kind: .stop)], for: secondKey)
        try await waitUntil { service.onRoute.count == 2 }
        let started = service.matchesStarted, revision = service.areaGeneration
        // Back in the first area: it was held second, now first.
        service.refresh(around: first)
        service.refresh(around: second)
        service.refresh(around: first)
        XCTAssertEqual(service.matchesStarted, started, "A reorder changes nothing on the route")
        XCTAssertEqual(service.areaGeneration, revision)
        XCTAssertEqual(Set(service.onRoute.map(\.id)), [1, 2])
    }

    /// Overlapping areas holding the same light: the newest fetch's copy wins whatever the order.
    func testDeduplicationPrefersTheNewestFetchInAnyOrder() {
        let old = TrafficSignal(id: 9, latitude: 40, longitude: -74, kind: .stop)
        var new = old
        new.isAllWay = true
        let a: (key: String, signals: [TrafficSignal]) = ("a", [old])
        let b: (key: String, signals: [TrafficSignal]) = ("b", [new])
        let order = ["a": 1, "b": 2]
        XCTAssertEqual(TrafficSignalService.candidates([a, b], fetchedOrder: order), [new])
        XCTAssertEqual(TrafficSignalService.candidates([b, a], fetchedOrder: order), [new])
    }

    func testStaleMatchIsDropped() async throws {
        let service = TrafficSignalService()
        let route = Self.straightRoute()
        service.setRoute(id: UUID(), coordinates: route)
        try await waitUntil { service.matchesApplied == 1 }
        let staleRoute = service.routeGeneration, area = service.areaGeneration
        let light = TrafficSignal(id: 5, latitude: route[3].latitude, longitude: route[3].longitude, kind: .light)
        // The route changed while a match was out.
        service.setRoute(id: UUID(), coordinates: Array(route.reversed()))
        service.apply([light], routeGeneration: staleRoute, areaGeneration: area)
        XCTAssertTrue(service.onRoute.isEmpty, "A match for the old route isn't applied")
        // The areas changed while a match was out.
        let current = service.routeGeneration
        service.remember([], for: "elsewhere")
        service.apply([light], routeGeneration: current, areaGeneration: area)
        XCTAssertTrue(service.onRoute.isEmpty, "A match for the old areas isn't applied")
    }

    /// Two changes in a row: only the second's answer lands.
    func testOnlyTheNewestMatchLands() async throws {
        let service = TrafficSignalService()
        let route = Self.straightRoute()
        let key = TrafficSignalService.tileKey(for: route[5])
        service.remember([TrafficSignal(id: 1, latitude: route[5].latitude, longitude: route[5].longitude, kind: .light)], for: key)
        service.setRoute(id: UUID(), coordinates: route)
        // Straight away a route that misses the light.
        let away = route.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude + 0.01) }
        service.setRoute(id: UUID(), coordinates: away)
        try await waitUntil { service.matchesApplied >= 1 }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(service.matchesApplied, 1)
        XCTAssertTrue(service.onRoute.isEmpty)
    }

    // MARK: - Helpers

    private func assertSameAnswer(_ signals: [TrafficSignal], _ route: [CLLocationCoordinate2D],
                                  file: StaticString = #filePath, line: UInt = #line) {
        let brute = TrafficSignalService.signals(signals, on: RouteLineMeasure(route))
        let indexed = TrafficSignalService.signals(signals, on: RouteSegmentIndex(route, reach: TrafficSignalService.onRouteMetres))
        XCTAssertEqual(indexed.map(\.id), brute.map(\.id), file: file, line: line)
        XCTAssertGreaterThan(brute.count, 20, "The fixture has to put lights on the route", file: file, line: line)
        XCTAssertLessThan(brute.count, signals.count, "...and off it", file: file, line: line)
    }

    private static func straightRoute() -> [CLLocationCoordinate2D] {
        (0..<40).map { CLLocationCoordinate2D(latitude: 40.70 + Double($0) * 0.002, longitude: -73.95) }
    }

    /// A staircase through a street grid: a block north, a block east, now and then two.
    private static func gridRoute(from start: CLLocationCoordinate2D, blocks: Int,
                                  rng: inout SeededGenerator) -> [CLLocationCoordinate2D] {
        var points = [start]
        for _ in 0..<blocks {
            let last = points[points.count - 1]
            let north = Bool.random(using: &rng)
            let step = Double(Int.random(in: 1...2, using: &rng)) * 0.0008
            points.append(north ? CLLocationCoordinate2D(latitude: last.latitude + step, longitude: last.longitude)
                                : CLLocationCoordinate2D(latitude: last.latitude, longitude: last.longitude + step))
        }
        return points
    }

    /// Lights scattered around the route: many on it (within a few metres), many near it (up to
    /// 60 m, either side of the 18 m line), the rest anywhere in the area.
    private static func signals(around route: [CLLocationCoordinate2D], count: Int,
                                rng: inout SeededGenerator) -> [TrafficSignal] {
        (0..<count).map { n in
            let base = route[Int.random(in: 0..<route.count, using: &rng)]
            let spread: Double = n % 3 == 0 ? 0.0002 : (n % 3 == 1 ? 0.0006 : 0.02)
            return TrafficSignal(id: Int64(n), latitude: base.latitude + Double.random(in: -spread...spread, using: &rng),
                                 longitude: base.longitude + Double.random(in: -spread...spread, using: &rng), kind: .light)
        }
    }

    private struct TimedOut: Error {}

    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { throw TimedOut() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// Deterministic randomness, so a failure reproduces.
private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
