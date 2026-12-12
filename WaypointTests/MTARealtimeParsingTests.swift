import XCTest
@testable import Waypoint

/// Offline tests for the GTFS-RT and alerts parsers, against tiny hand-built fixtures.
final class MTARealtimeParsingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Minimal protobuf encoder for fixtures

    private func varint(_ value: UInt64) -> [UInt8] {
        var v = value, out: [UInt8] = []
        repeat {
            var byte = UInt8(v & 0x7F); v >>= 7
            if v != 0 { byte |= 0x80 }
            out.append(byte)
        } while v != 0
        return out
    }
    private func field(_ n: Int, _ v: UInt64) -> [UInt8] { varint(UInt64(n << 3)) + varint(v) }
    private func field(_ n: Int, _ bytes: [UInt8]) -> [UInt8] { varint(UInt64(n << 3 | 2)) + varint(UInt64(bytes.count)) + bytes }
    private func field(_ n: Int, _ s: String) -> [UInt8] { field(n, Array(s.utf8)) }

    private func stop(_ id: String, departs offset: TimeInterval?, arrives arrivalOffset: TimeInterval? = nil) -> [UInt8] {
        var b = field(4, id)
        if let arrivalOffset { b += field(2, field(2, UInt64(now.timeIntervalSince1970 + arrivalOffset))) }
        if let offset { b += field(3, field(2, UInt64(now.timeIntervalSince1970 + offset))) }
        return field(2, b)
    }
    private func trip(route: String, stops: [[UInt8]]) -> [UInt8] {
        let update = field(1, field(5, route)) + stops.flatMap { $0 }
        return field(2, field(1, "e") + field(3, update))
    }
    private func feed(headerAge: TimeInterval, trips: [[UInt8]]) -> Data {
        let header = field(1, "2.0") + field(3, UInt64(now.timeIntervalSince1970 - headerAge))
        return Data(field(1, header) + trips.flatMap { $0 })
    }

    // MARK: Departures

    func testKeepsOnlyTripsThatReachTheExitAfterBoarding() throws {
        let data = feed(headerAge: 20, trips: [
            // Southbound: boards M11 then reaches A38 — correct direction.
            trip(route: "J", stops: [stop("M11S", departs: 300), stop("A38S", departs: 1200)]),
            // Northbound: A38 before M11 — wrong direction, must be dropped.
            trip(route: "J", stops: [stop("A38N", departs: 100), stop("M11N", departs: 900)]),
            // Already departed.
            trip(route: "J", stops: [stop("M11S", departs: -60), stop("A38S", departs: 600)]),
            // Another line in the same feed.
            trip(route: "Z", stops: [stop("M11S", departs: 120), stop("A38S", departs: 800)]),
            // Earlier train, listed later: result must be sorted.
            trip(route: "J", stops: [stop("M11S", departs: 60), stop("A38S", departs: 960)]),
        ])
        let parsed = try XCTUnwrap(MTARealtimeService.parseDepartures(data, routeID: "J", boarding: "M11", exit: "A38", now: now))
        XCTAssertEqual(parsed.times.map { $0.timeIntervalSince(now) }, [60, 300])
        XCTAssertEqual(parsed.feedTimestamp, now.addingTimeInterval(-20))
    }

    func testFallsBackToArrivalWhenNoDepartureAndAcceptsExpressVariant() throws {
        let data = feed(headerAge: 0, trips: [
            trip(route: "6X", stops: [stop("619S", departs: nil, arrives: 240), stop("635S", departs: 900)]),
        ])
        let parsed = try XCTUnwrap(MTARealtimeService.parseDepartures(data, routeID: "6", boarding: "619", exit: "635", now: now))
        XCTAssertEqual(parsed.times.map { $0.timeIntervalSince(now) }, [240])
    }

    func testNonFeedPayloadIsUnavailableNotEmpty() {
        let html = Data("<html>Sign in to Wi-Fi</html>".utf8)
        XCTAssertNil(MTARealtimeService.parseDepartures(html, routeID: "J", boarding: "M11", exit: "A38", now: now))
    }

    func testExpressLinesResolveToTheirBaseFeed() {
        XCTAssertEqual(MTARealtimeService.feedURL(routeID: "6X"), MTARealtimeService.feedURL(routeID: "6"))
        XCTAssertEqual(MTARealtimeService.feedURL(routeID: "FX"), MTARealtimeService.feedURL(routeID: "F"))
        XCTAssertNil(MTARealtimeService.feedURL(routeID: "B43"))
    }

    func testNearbyBoardKeepsBothDirectionsButNotCancelledSkippedOrTerminatingTrips() throws {
        let boarding = stop("619S", departs: 120)
        let next = stop("620S", departs: 240)
        let cancelled = field(1, field(5, "6") + field(4, 3)) + boarding + next
        let skipped = field(2, field(4, "621S") + field(5, 1))
        let data = feed(headerAge: 10, trips: [
            trip(route: "6", stops: [boarding, skipped, next]),
            trip(route: "6X", stops: [stop("619N", departs: 90), stop("618N", departs: 160)]),
            trip(route: "6", stops: [boarding]),
            field(2, field(3, cancelled))
        ])
        let board = NearbyTransit.subwayBoard(data, line: "6", stop: "619", now: now,
                                               names: ["620": "South", "618": "North", "621": "Skipped"])
        XCTAssertEqual(board, .received(now.addingTimeInterval(-10), [
            .init(line: "6X", destination: .nextStop("North"), time: now.addingTimeInterval(90)),
            .init(line: "6", destination: .nextStop("South"), time: now.addingTimeInterval(120))
        ]))
    }

    // MARK: Staleness

    func testStatusFromFeedAge() {
        XCTAssertEqual(MTARealtimeService.status(feedTimestamp: now.addingTimeInterval(-30), now: now),
                       .live(asOf: now.addingTimeInterval(-30)))
        XCTAssertEqual(MTARealtimeService.status(feedTimestamp: now.addingTimeInterval(-600), now: now),
                       .stale(asOf: now.addingTimeInterval(-600)))
        XCTAssertEqual(MTARealtimeService.status(feedTimestamp: nil, now: now), .unavailable)
    }

    @MainActor
    func testFreshnessWording() {
        XCTAssertEqual(TransitFreshness.text(for: .live(asOf: now.addingTimeInterval(-20)), now: now), "Live · updated 20s ago")
        XCTAssertEqual(TransitFreshness.text(for: .stale(asOf: now.addingTimeInterval(-600)), now: now),
                       "Live times are 10 min old. Showing the schedule")
        XCTAssertEqual(TransitFreshness.text(for: .unavailable, now: now), "Live times unavailable. Showing the schedule")
        XCTAssertNil(TransitFreshness.text(for: .idle, now: now))
    }

    // MARK: Alerts

    func testAlertsFilterByRouteStationAndActivePeriod() throws {
        let t = Int(now.timeIntervalSince1970)
        let json = """
        {"entity":[
          {"alert":{"informed_entity":[{"route_id":"6X"}],"active_period":[{"start":\(t - 60),"end":\(t + 60)}],
                    "header_text":{"translation":[{"text":"<p>x</p>","language":"en-html"},{"text":"6 trains skip 33 St","language":"en"}]}}},
          {"alert":{"informed_entity":[{"route_id":"6"}],"active_period":[{"start":\(t + 3600),"end":\(t + 7200)}],
                    "header_text":{"translation":[{"text":"Tonight only","language":"en"}]}}},
          {"alert":{"informed_entity":[{"route_id":"L"}],
                    "header_text":{"translation":[{"text":"L delays","language":"en"}]}}},
          {"alert":{"informed_entity":[{"stop_id":"635N"}],"active_period":[{"start":\(t - 60),"end":0}],
                    "header_text":{"translation":[{"text":"Elevator out at 14 St","language":"en"}]}}},
          {"alert":{"informed_entity":[{"route_id":"6"}],
                    "header_text":{"translation":[{"text":"6 trains skip 33 St","language":"en"}]}}}
        ]}
        """
        let alerts = try XCTUnwrap(MTARealtimeService.parseAlerts(Data(json.utf8), routeID: "6", stations: ["619", "635"], now: now))
        XCTAssertEqual(alerts, ["6 trains skip 33 St", "Elevator out at 14 St"])
    }

    func testBrokenAlertsPayloadIsNil() {
        XCTAssertNil(MTARealtimeService.parseAlerts(Data("oops".utf8), routeID: "6", stations: [], now: now))
    }
}
