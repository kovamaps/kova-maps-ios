import CoreLocation
import XCTest
@testable import Waypoint

@MainActor
final class NearbyTransitTests: XCTestCase {
    func testNearbyUsesPhysicalStopsAndBoundsResults() async throws {
        let center = CLLocationCoordinate2D(latitude: 40.7518, longitude: -73.97685)
        let stations = await NearbyTransit.stops(near: center, bus: false)
        XCTAssertTrue(stations.contains { $0.id == "631" && $0.lines.contains("4") })
        XCTAssertTrue(stations.contains { $0.id == "723" && $0.lines.contains("7") })
        let buses = await NearbyTransit.stops(near: center, bus: true)
        XCTAssertLessThanOrEqual(buses.count, 12)
        XCTAssertEqual(buses.map(\.meters), buses.map(\.meters).sorted())
        let bus = try XCTUnwrap(buses.first)
        let line = try XCTUnwrap(bus.lines.first)
        let result = await NearbyTransit.load(stop: bus, line: line, proxy: nil)
        XCTAssertEqual(result, .unconfigured)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await NearbyTransit.load(stop: bus, line: line, proxy: nil)
        }
        let cancelled = await task.value
        XCTAssertEqual(cancelled, .unavailable)
        let outside = await NearbyTransit.stops(near: .init(latitude: 0, longitude: 0), bus: false)
        XCTAssertTrue(outside.isEmpty)
    }

    func testBoardUsesMonitoredDepartureAndRejectsFailedDelivery() {
        let now = Date(timeIntervalSince1970: 1767225600)
        func board(status: Bool, monitored: Bool) -> NearbyTransit.Board {
            let data = Data("""
            {"Siri":{"ServiceDelivery":{"StopMonitoringDelivery":[{
              "ResponseTimestamp":"2026-01-01T00:00:00Z","Status":\(status),
              "MonitoredStopVisit":[{"MonitoredVehicleJourney":{
                "Monitored":\(monitored),"DestinationName":"Pier",
                "MonitoredCall":{"ExpectedArrivalTime":"2026-01-01T00:01:00Z",
                                 "ExpectedDepartureTime":"2026-01-01T00:02:00.000Z"}}}]}]}}}
            """.utf8)
            return NearbyTransit.busBoard(data, line: "M42", now: now)
        }
        XCTAssertEqual(board(status: true, monitored: true),
                       .received(now, [.init(line: "M42", destination: .toward("Pier"), time: now.addingTimeInterval(120))]))
        XCTAssertEqual(board(status: true, monitored: false), .received(now, []))
        XCTAssertEqual(board(status: false, monitored: true), .unavailable)
    }

    func testBusTimeRejectsScheduleAndAgesOut() {
        let data = Data("""
        {"Siri":{"ServiceDelivery":{"ResponseTimestamp":"2026-01-01T00:00:00Z","StopMonitoringDelivery":[{
          "MonitoredStopVisit":[
            {"MonitoredVehicleJourney":{"DestinationName":"East","MonitoredCall":{"ExpectedArrivalTime":"2026-01-01T00:02:00.000Z"}}},
            {"MonitoredVehicleJourney":{"DestinationName":"West","MonitoredCall":{"AimedArrivalTime":"2026-01-01T00:03:00Z"}}}
          ]}]}}}
        """.utf8)
        let now = Date(timeIntervalSince1970: 1767225600)
        let board = NearbyTransit.busBoard(data, line: "M42", now: now)
        XCTAssertEqual(board, .received(now, [.init(line: "M42", destination: .toward("East"), time: now.addingTimeInterval(120))]))
        XCTAssertEqual(board.current(at: now.addingTimeInterval(120)), .received(now, []))
        XCTAssertEqual(board.current(at: now.addingTimeInterval(181)), .stale)
        XCTAssertEqual(NearbyTransit.busBoard(Data(), line: "M42", now: now), .unavailable)
    }
}
