import XCTest
@testable import Waypoint

final class MapboxTransitTradeoffsTests: XCTestCase {
    private func route(seconds: Double = 1200, walks: [Double?] = [120, 180], rides: Int = 1) -> RouteOption {
        let step = TransitStep(lineName: "A", lineShortName: "A", vehicle: "SUBWAY",
                               departureStop: "Start", arrivalStop: "End", numStops: 3,
                               headsign: nil, color: nil)
        var route = RouteOption(coordinates: [], travelTime: seconds, distanceMeters: 1000,
                                summary: "Test", transitSteps: Array(repeating: step, count: rides))
        route.transitSegments = walks.map { duration in
            TransitSegment(coordinates: [], range: 0..<1, isWalk: true, lineLabel: nil,
                           providerColor: nil, isSubway: false, seconds: duration)
        } + (0..<rides).map { _ in
            TransitSegment(coordinates: [], range: 0..<1, isWalk: false, lineLabel: "A",
                           providerColor: nil, isSubway: true, seconds: 600)
        }
        return route
    }

    func testWalkingIncludesAllWalksAndRoundsTotalUp() {
        var option = route(walks: [61, 61, 61])
        option.transitLegs = [.walk(minutes: 1)] // Deliberately incomplete display list.
        XCTAssertEqual(MapboxTransitTradeoffs.walkingMinutes(option), 4)
    }

    func testUnknownWalkingNeverBecomesZeroOrBest() {
        let known = route(walks: [600])
        for duration in [nil, 0, -1, .nan, .infinity] as [Double?] {
            let unknown = route(seconds: 900, walks: [duration])
            XCTAssertNil(MapboxTransitTradeoffs.walkingMinutes(unknown))
            XCTAssertEqual(MapboxTransitTradeoffs.ranked([unknown, known], by: .lessWalking).first?.id, known.id)
            XCTAssertTrue(MapboxTransitTradeoffs.summary(unknown, among: [known]).contains("Walking time unavailable"))
        }
    }

    func testIncompleteGeometryAndNonTransitHaveUnknownTotals() {
        var option = route()
        option.transitSegments = []
        XCTAssertNil(MapboxTransitTradeoffs.walkingMinutes(option))
        option = route(rides: 2)
        option.transitSegments.removeLast()
        XCTAssertNil(MapboxTransitTradeoffs.walkingMinutes(option))
        XCTAssertNil(MapboxTransitTradeoffs.transfers(route(rides: 0)))
    }

    func testEachPreferenceChoosesItsOwnTradeoff() {
        let fast = route(seconds: 600, walks: [600], rides: 3)
        let shortWalk = route(seconds: 900, walks: [60], rides: 2)
        let direct = route(seconds: 1200, walks: [300], rides: 1)
        let routes = [direct, shortWalk, fast]
        XCTAssertEqual(MapboxTransitTradeoffs.ranked(routes, by: .fastest).first?.id, fast.id)
        XCTAssertEqual(MapboxTransitTradeoffs.ranked(routes, by: .lessWalking).first?.id, shortWalk.id)
        XCTAssertEqual(MapboxTransitTradeoffs.ranked(routes, by: .fewerTransfers).first?.id, direct.id)
        XCTAssertEqual(MapboxTransitTradeoffs.summary(direct, among: routes),
                       "Direct ride · ~5 min walking")
        XCTAssertTrue(MapboxTransitTradeoffs.summary(shortWalk, among: routes).hasPrefix("1 transfer ·"))
    }

    func testTiesPreferFasterThenProviderOrder() {
        let slow = route(seconds: 1500)
        let first = route()
        let second = route()
        for preference in MapboxTransitTradeoffs.Preference.allCases {
            XCTAssertEqual(MapboxTransitTradeoffs.ranked([slow, first, second], by: preference).map(\.id),
                           [first.id, second.id, slow.id])
        }
        XCTAssertTrue(MapboxTransitTradeoffs.ranked([], by: .fastest).isEmpty)
    }

    func testFastestUsesDestinationArrivalIncludingExitWalk() {
        func scheduled(_ arrival: String, duration: Double, exitWalk: Double) -> RouteOption {
            let step = TransitStep(lineName: "A", lineShortName: "A", vehicle: "SUBWAY",
                departureStop: "Start", arrivalStop: "End", numStops: 3,
                headsign: nil, color: nil, arrivalISO: arrival)
            var option = RouteOption(coordinates: [], travelTime: duration, distanceMeters: 1000,
                                     summary: "Test", transitSteps: [step])
            option.transitSegments = [TransitSegment(coordinates: [], range: 0..<1,
                isWalk: false, lineLabel: "A", providerColor: nil, isSubway: true, rideIndex: 0, seconds: 600)]
            option.transitSegments.append(TransitSegment(coordinates: [], range: 0..<1,
                isWalk: true, lineLabel: nil, providerColor: nil, isSubway: false, seconds: exitWalk))
            return option
        }
        let early = scheduled("2026-11-09T08:26:00Z", duration: 780, exitWalk: 60)
        let later = scheduled("2026-11-09T08:34:00Z", duration: 720, exitWalk: 60)
        let longExit = scheduled("2026-11-09T08:25:00Z", duration: 600, exitWalk: 900)
        let routes = [later, longExit, early]
        XCTAssertEqual(MapboxTransitTradeoffs.ranked(routes, by: .fastest).map(\.id), [early.id, later.id, longExit.id])
        XCTAssertEqual(MapboxTransitTradeoffs.arrivalTag(early, among: routes), "Fastest")
        XCTAssertEqual(MapboxTransitTradeoffs.arrivalTag(later, among: routes), "+8 min vs fastest")
        XCTAssertNil(MapboxTransitTradeoffs.arrivalTag(route(), among: routes))
    }

    func testCompleteRouteWithoutWalkingHasZeroWalking() {
        XCTAssertEqual(MapboxTransitTradeoffs.walkingMinutes(route(walks: [])), 0)
    }
}
