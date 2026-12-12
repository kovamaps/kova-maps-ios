import XCTest
@testable import Waypoint

final class MapboxConnectionLabTests: XCTestCase {
    private func route(walk: Double? = 120, departure: String? = "2026-11-09T00:05:00Z") -> RouteOption {
        let inbound = TransitStep(lineName: "A", lineShortName: nil, vehicle: "SUBWAY",
                                  departureStop: "Start", arrivalStop: "Transfer", numStops: nil,
                                  headsign: nil, color: nil, arrivalISO: "2026-11-08T23:58:00Z")
        let outbound = TransitStep(lineName: "B", lineShortName: nil, vehicle: "BUS",
                                   departureStop: "Transfer", arrivalStop: "End", numStops: nil,
                                   headsign: nil, color: nil, departureISO: departure)
        var route = RouteOption(coordinates: [], travelTime: 1800, distanceMeters: 1000,
                                summary: "Test", transitSteps: [inbound, outbound])
        route.transitSegments = [segment(ride: 0), segment(walk: walk), segment(ride: 1)]
        return route
    }

    private func segment(ride: Int? = nil, walk: Double? = 120) -> TransitSegment {
        TransitSegment(coordinates: [], range: 0..<1, isWalk: ride == nil, lineLabel: nil,
                       providerColor: nil, isSubway: false, rideIndex: ride, seconds: walk)
    }

    func testStationIdentityRequiresTheWholeNameOnThisLine() {
        let pair = MTASubwayData.connectionStations(line: "L", from: "Bedford Avenue", to: "Union Sq-14 St")
        XCTAssertEqual(pair?.boarding, "L08")
        XCTAssertEqual(pair?.exit, "L03")
        XCTAssertNil(MTASubwayData.connectionStations(line: "L", from: "Bedford", to: "8 Av"))
        XCTAssertNil(MTASubwayData.connectionStations(line: "A", from: "Bedford Av", to: "14 St"))
    }

    func testLiveMarginUsesExitArrivalWalkAndPlatformAllowance() {
        let now = Date()
        func prediction(_ board: Double, _ arrival: Double? = nil) -> ConnectionPredictions.Match {
            .init(board: now.addingTimeInterval(board), arrival: arrival.map(now.addingTimeInterval), asOf: now)
        }
        let connection = MapboxConnectionLab.connections(for: route())[0]
        let inbound = prediction(60, 600)
        XCTAssertEqual(connection.liveMargin(inbound: inbound, outbound: prediction(930), now: now), 90)
        XCTAssertEqual(connection.liveMargin(inbound: inbound, outbound: prediction(780), now: now), -60)
        XCTAssertEqual(connection.liveMargin(inbound: inbound, outbound: prediction(840), now: now), 0)
        XCTAssertNil(connection.liveMargin(inbound: prediction(60), outbound: prediction(930), now: now))
        XCTAssertEqual(connection.liveMargin(inbound: inbound, outbound: prediction(930), now: now.addingTimeInterval(60)), 90)
        XCTAssertNil(connection.liveMargin(inbound: prediction(240, 600), outbound: prediction(930),
                                           now: now.addingTimeInterval(181)))
        XCTAssertNil(MapboxConnectionLab.connections(for: route(walk: nil))[0]
            .liveMargin(inbound: inbound, outbound: prediction(930), now: now))
        XCTAssertEqual(connection.cushion(delayMinutes: 1), 240)
    }

    func testMidnightTransferSubtractsWalkAndHypotheticalDelay() throws {
        let connection = try XCTUnwrap(MapboxConnectionLab.connections(for: route()).first)
        XCTAssertEqual(connection.scheduledGap, 420)
        XCTAssertEqual(connection.cushion(delayMinutes: 0), 300)
        XCTAssertEqual(connection.cushion(delayMinutes: 5), 0)
        XCTAssertEqual(connection.cushion(delayMinutes: 6), -60)
    }

    func testMissingAndInvalidWalksNeverImplySafeConnection() {
        for walk in [nil, 0, -1, .nan, .infinity] as [Double?] {
            XCTAssertNil(MapboxConnectionLab.connections(for: route(walk: walk))[0].cushion(delayMinutes: 0))
        }
    }

    func testMissingDuplicateAndReorderedRideMappingsAreUnknown() {
        for segments in [[], [segment(ride: 0)], [segment(ride: 1), segment(ride: 0)],
                         [segment(ride: 0), segment(ride: 0), segment(ride: 1)]] {
            var option = route()
            option.transitSegments = segments
            XCTAssertNil(MapboxConnectionLab.connections(for: option)[0].walkingSeconds)
        }
    }

    func testAllIntermediateWalksCountButAccessAndExitDoNot() {
        var option = route()
        option.transitSegments = [segment(walk: 999), segment(ride: 0), segment(walk: 60),
                                  segment(walk: 90), segment(ride: 1), segment(walk: 999)]
        XCTAssertEqual(MapboxConnectionLab.connections(for: option)[0].walkingSeconds, 150)
        option.transitSegments = [segment(ride: 0), segment(ride: 1)]
        XCTAssertEqual(MapboxConnectionLab.connections(for: option)[0].walkingSeconds, 0)
    }

    func testInvalidScheduleAndFractionalTimestamps() {
        for timestamp in [nil, "bad", "2026-11-08T23:50:00Z"] as [String?] {
            let option = route(departure: timestamp)
            XCTAssertNil(MapboxConnectionLab.connections(for: option)[0].scheduledGap)
        }
        let option = route(departure: "2026-11-09T01:05:00.000+01:00")
        XCTAssertEqual(MapboxConnectionLab.connections(for: option)[0].scheduledGap, 420)
    }

    func testEachTransferUsesItsOwnScheduleWithoutAccumulatingDelay() {
        var option = route()
        var steps = option.transitSteps
        steps[1].arrivalISO = "2026-11-09T00:15:00Z"
        var third = steps[1]
        third.departureISO = "2026-11-09T00:25:00Z"
        steps.append(third)
        option = RouteOption(coordinates: [], travelTime: 3600, distanceMeters: 1000,
                             summary: "Two transfers", transitSteps: steps)
        option.transitSegments = [segment(ride: 0), segment(walk: 120), segment(ride: 1),
                                  segment(walk: 60), segment(ride: 2)]
        let connections = MapboxConnectionLab.connections(for: option)
        XCTAssertEqual(connections.map(\.id), [1, 2])
        XCTAssertEqual(connections.map { $0.cushion(delayMinutes: 5) }, [0, 240])
    }

    func testDirectRouteAndInvalidSimulationInputs() {
        var option = route()
        option = RouteOption(coordinates: [], travelTime: 600, distanceMeters: 100,
                             summary: "Direct", transitSteps: [option.transitSteps[0]])
        XCTAssertTrue(MapboxConnectionLab.connections(for: option).isEmpty)
        let connection = MapboxConnectionLab.connections(for: route())[0]
        for delay in [-1, 16, .infinity, .nan] {
            XCTAssertNil(connection.cushion(delayMinutes: delay))
        }
        XCTAssertEqual(MapboxConnectionLab.duration(59), "0m 59s")
        XCTAssertEqual(MapboxConnectionLab.duration(-61), "1m 1s")
        XCTAssertEqual(MapboxConnectionLab.duration(.nan), "Unavailable")
    }
}
