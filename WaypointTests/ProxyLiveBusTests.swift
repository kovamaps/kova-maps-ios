import XCTest
@testable import Waypoint

@MainActor
final class ProxyLiveBusTests: XCTestCase {
    private typealias Service = MTABusRealtimeService
    private let now = Date(timeIntervalSince1970: 1_798_696_628) // 2026-12-31T00:57:08-05:00

    private func fixture() throws -> Data {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "bus-arrivals-m15", withExtension: "json"))
        return try Data(contentsOf: url)
    }

    func testRecordedM15() throws {
        let data = try fixture()
        let buses = Service.buses(from: data, direction: "0", now: now)
        XCTAssertEqual(buses.map(\.id), ["MTA NYCT_6051", "MTA NYCT_5316", "MTA NYCT_5329"])
        XCTAssertEqual(buses.map(\.coordinate.latitude), [40.739313, 40.703106, 40.702022])
        XCTAssertEqual(buses.map(\.coordinate.longitude), [-73.97676, -74.010862, -74.012738])
        for (bus, heading) in zip(buses, [36.22576, 76.388476, 345.42578]) {
            XCTAssertEqual(try XCTUnwrap(bus.heading), heading, accuracy: 0.000001)
        }
        let arrivals = try XCTUnwrap(Service.arrivals(from: data, direction: "0", now: now))
        XCTAssertEqual(arrivals.map(\.stopsAway), [14, 36, 36, nil])
        XCTAssertTrue(arrivals.allSatisfy(\.isLive))
        XCTAssertEqual(try XCTUnwrap(arrivals.last).time.timeIntervalSince(now), 3274.187, accuracy: 0.001)
        XCTAssertTrue(Service.buses(from: data, direction: "1", now: now).isEmpty)
        XCTAssertEqual(Service.arrivals(from: data, direction: "1", now: now), [])

        guard case let .received(timestamp, rows) = NearbyTransit.busBoard(data, line: "M15", now: now) else {
            return XCTFail("Missing M15 board")
        }
        XCTAssertEqual(timestamp.timeIntervalSince(now), -0.315, accuracy: 0.001)
        XCTAssertEqual(rows.map(\.time), arrivals.map(\.time))
        XCTAssertEqual(rows.first?.destination, .toward("EAST HARLEM 125 ST via 1 AV"))
    }

    func testReportsAgeIndividually() throws {
        let data = try fixture()
        let later = now.addingTimeInterval(76)
        XCTAssertEqual(Service.buses(from: data, now: later).map(\.id), ["MTA NYCT_6051", "MTA NYCT_5329"])
        XCTAssertEqual(Service.arrivals(from: data, now: later)?.map(\.isLive), [true, false, true, true])
    }

    private func reply(omitting field: String = "", status: Any = ["layover"]) throws -> Data {
        var journey: [String: Any] = [
            "VehicleRef": "bus", "VehicleLocation": ["Latitude": 40.73, "Longitude": -73.97],
            "Bearing": 90, "Monitored": true, "DirectionRef": "0", "ProgressStatus": status,
            "MonitoredCall": ["ExpectedArrivalTime": "2026-12-31T06:00:00Z", "NumberOfStopsAway": 3] as [String: Any]
        ]
        if field == "ExpectedArrivalTime" { journey["MonitoredCall"] = [String: Any]() }
        else { journey[field] = nil }
        var visit: [String: Any] = ["RecordedAtTime": "2026-12-31T05:57:04Z", "MonitoredVehicleJourney": journey]
        visit[field] = nil
        let delivery = ["StopMonitoringDelivery": [["MonitoredStopVisit": [visit]]]]
        return try JSONSerialization.data(withJSONObject: ["Siri": ["ServiceDelivery": delivery]])
    }

    func testMissingVehicleFields() throws {
        for field in ["RecordedAtTime", "VehicleRef", "VehicleLocation", "Bearing", "Monitored", "DirectionRef", "ProgressStatus"] {
            let data = try reply(omitting: field)
            let direction = field == "DirectionRef" ? "1" : "0"
            let buses = Service.buses(from: data, direction: direction, now: now)
            let canPlace = !["RecordedAtTime", "VehicleRef", "VehicleLocation"].contains(field)
            XCTAssertEqual(buses.map(\.id), canPlace ? ["bus"] : [], field)
            if canPlace { XCTAssertEqual(buses.first?.heading, field == "Bearing" ? nil : 0, field) }
            XCTAssertEqual(Service.arrivals(from: data, direction: direction, now: now)?.map(\.isLive), [true], field)
        }
    }

    func testCombinedPreviousTripStatus() throws {
        for status in [["layover,prevTrip"], "layover,prevTrip"] as [Any] {
            let data = try reply(status: status)
            XCTAssertTrue(Service.buses(from: data, now: now).isEmpty)
            XCTAssertEqual(Service.arrivals(from: data, now: now)?.map(\.stopsAway), [nil])
        }
    }

    func testLocationWithoutTime() throws {
        let data = try reply(omitting: "ExpectedArrivalTime")
        XCTAssertEqual(Service.buses(from: data, now: now).map(\.id), ["bus"])
        XCTAssertEqual(Service.arrivals(from: data, now: now), [])
        XCTAssertEqual(NearbyTransit.busBoard(data, line: "M15", now: now), .unavailable)
    }

    func testOlderProxyStillGivesTimes() throws {
        let data = Data(NearbyTransitTests.proxyTrimmed.utf8)
        let clock = Date(timeIntervalSince1970: 1_767_225_600)
        XCTAssertTrue(Service.buses(from: data, now: clock).isEmpty)
        let arrivals = try XCTUnwrap(Service.arrivals(from: data, now: clock))
        XCTAssertEqual(arrivals.map(\.isLive), [true, true, false])
        guard case let .received(timestamp, rows) = NearbyTransit.busBoard(data, line: "M15+", now: clock) else {
            return XCTFail("Missing legacy board")
        }
        XCTAssertEqual(timestamp, clock)
        XCTAssertEqual(rows.map(\.time), arrivals.filter(\.isLive).map(\.time))
    }
}
