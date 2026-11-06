import XCTest
@testable import Waypoint

final class MapboxTransitEffortTests: XCTestCase {
    func testWalksIncludeDestinationAndRoundAfterSumming() {
        XCTAssertEqual(MapboxTransitEffort.walkingMinutes(durations: ["61s", "29s", "91s"]), 4)
        XCTAssertEqual(MapboxTransitEffort.walkingMinutes(durations: ["20s", "20s"]), 1)
        XCTAssertEqual(MapboxTransitEffort.walkingMinutes(durations: ["0s"]), 0)
    }

    func testMissingAndMalformedWalkingDataStayUnknown() {
        let cases: [[String?]] = [[], [nil], ["60s", nil], ["-1s"], ["NaNs"], ["infs"], ["12"], ["oops"], ["1e30s"]]
        for durations in cases {
            XCTAssertNil(MapboxTransitEffort.walkingMinutes(durations: durations))
        }
    }

    func testTradeoffUsesFastestTimeNotArrayOrder() {
        let slower = route(minutes: 34, rides: 1, walking: 5)
        let fastest = route(minutes: 30, rides: 3, walking: 10)
        XCTAssertEqual(MapboxTransitEffort.comparison(for: slower, alternatives: [slower, fastest]),
                       "2 fewer transfers · 5 min less walking — about 4 min longer vs. fastest option")
        XCTAssertNil(MapboxTransitEffort.comparison(for: fastest, alternatives: [slower, fastest]))
    }

    func testNoBenefitAndNonTransitDoNotGetBadges() {
        let fastest = route(minutes: 30, rides: 1, walking: 5)
        let slower = route(minutes: 35, rides: 2, walking: 8)
        XCTAssertNil(MapboxTransitEffort.comparison(for: slower, alternatives: [fastest, slower]))
        XCTAssertNil(MapboxTransitEffort.summary(for: route(minutes: 10, rides: 0)))
        XCTAssertNil(MapboxTransitEffort.comparison(for: slower, alternatives: []))
    }

    func testUnknownWalkingIsNotZeroAndTiesAreHonest() {
        let fastest = route(minutes: 30, rides: 2, walking: 15)
        let direct = route(minutes: 30, rides: 1)
        XCTAssertEqual(MapboxTransitEffort.summary(for: direct), "No transfers")
        XCTAssertEqual(MapboxTransitEffort.comparison(for: direct, alternatives: [fastest, direct]),
                       "1 fewer transfer — same estimated time vs. fastest option")
    }

    func testWalkingOnlyBenefitAndSmallDifferences() {
        let fastest = route(minutes: 20, rides: 1, walking: 10)
        let easier = route(minutes: 22, rides: 1, walking: 7)
        XCTAssertEqual(MapboxTransitEffort.summary(for: easier), "No transfers · About 7 min walking")
        XCTAssertEqual(MapboxTransitEffort.comparison(for: easier, alternatives: [fastest]),
                       "3 min less walking — about 2 min longer vs. fastest option")
        XCTAssertNil(MapboxTransitEffort.comparison(for: route(minutes: 22, rides: 1, walking: 9), alternatives: [fastest]))
    }

    private func route(minutes: Double, rides: Int, walking: Int? = nil) -> RouteOption {
        var route = RouteOption(coordinates: [], travelTime: minutes * 60, distanceMeters: 1000, summary: "",
                                transitSteps: (0..<rides).map { _ in
            TransitStep(lineName: "A", lineShortName: "A", vehicle: "SUBWAY", departureStop: "Start",
                        arrivalStop: "End", numStops: nil, headsign: nil, color: nil)
        })
        route.transitWalkingMinutes = walking
        return route
    }
}
