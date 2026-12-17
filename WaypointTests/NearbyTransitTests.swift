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
        let directWithoutMTAKey = GoogleProxy.direct(.init(google: "g", mta: nil, bundleID: "b"))
        let noKey = await NearbyTransit.load(stop: bus, line: line, proxy: directWithoutMTAKey)
        XCTAssertEqual(noKey, .unconfigured, "a direct build without an MTA key says so instead of failing every 45 s")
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

    // MARK: The two shapes Bus Time reaches the board in

    /// 2026-01-01T00:00:00Z, which Bus Time writes as 2025-12-31T19:00:00.000-05:00.
    private let now = Date(timeIntervalSince1970: 1767225600)

    /// Bus Time's direct SIRI v2 reply (`KOVA_SERVICE_ROUTE` direct, the default), trimmed to two
    /// visits but otherwise as sent: names are arrays, no ExpectedDepartureTime mid-route.
    static let directSIRI = """
    {"Siri":{"ServiceDelivery":{"ResponseTimestamp":"2025-12-31T19:00:00.000-05:00","StopMonitoringDelivery":[{
      "MonitoredStopVisit":[
        {"MonitoredVehicleJourney":{"LineRef":"MTA NYCT_M15+","DirectionRef":"1",
          "FramedVehicleJourneyRef":{"DataFrameRef":"2025-12-31","DatedVehicleJourneyRef":"MTA NYCT_OH_D5-Weekday-SDon-112400_M15_627"},
          "JourneyPatternRef":"MTA_M15+0137","PublishedLineName":["M15-SBS"],"OperatorRef":"MTA NYCT",
          "OriginRef":"MTA_803041","DestinationRef":"MTA_903077","DestinationName":["SELECT BUS SOUTH FERRY"],
          "SituationRef":[],"Monitored":true,"VehicleLocation":{"Longitude":-73.95,"Latitude":40.78},"Bearing":235.0,
          "ProgressRate":"normalProgress","BlockRef":"MTA NYCT_OH_D5-Weekday-SDon_E_OH_33600_M15-627","VehicleRef":"MTA NYCT_6015",
          "MonitoredCall":{"AimedArrivalTime":"2025-12-31T19:03:30.000-05:00","ExpectedArrivalTime":"2025-12-31T19:04:00.000-05:00",
            "ArrivalProximityText":["1 stop away"],"DistanceFromStop":420,"NumberOfStopsAway":1,"StopPointRef":"MTA_401921",
            "VisitNumber":1,"StopPointName":["2 AV/E 57 ST"],
            "Extensions":{"Distances":{"PresentableDistance":"1 stop away","DistanceFromCall":420.5,"StopsFromCall":1,"CallDistanceAlongRoute":5300.1}}},
          "OnwardCalls":{}},
         "RecordedAtTime":"2025-12-31T18:59:40.000-05:00"},
        {"MonitoredVehicleJourney":{"LineRef":"MTA NYCT_M15+","PublishedLineName":["M15-SBS"],
          "DestinationName":["SELECT BUS SOUTH FERRY"],"Monitored":true,"VehicleRef":"MTA NYCT_6021",
          "MonitoredCall":{"ExpectedArrivalTime":"2025-12-31T19:09:00.000-05:00","StopPointName":["2 AV/E 57 ST"],
            "Extensions":{"Distances":{"PresentableDistance":"2 stops away","StopsFromCall":2}}}},
         "RecordedAtTime":"2025-12-31T18:59:50.000-05:00"}
      ],
      "ResponseTimestamp":"2025-12-31T19:00:00.000-05:00","ValidUntil":"2025-12-31T19:01:00.000-05:00"}],
      "SituationExchangeDelivery":[]}}}
    """

    /// The same stop through Kova's proxy (`KOVA_SERVICE_ROUTE = proxy`): kova-web's
    /// `trimBusReply` (supabase/functions/google/bustime.ts) keeps only each call's
    /// ExpectedArrivalTime, AimedArrivalTime and StopsFromCall, and drops visits with neither
    /// time. No ResponseTimestamp, RecordedAtTime, Monitored, DestinationName or departure time.
    static let proxyTrimmed = """
    {"Siri":{"ServiceDelivery":{"StopMonitoringDelivery":[{"MonitoredStopVisit":[
      {"MonitoredVehicleJourney":{"MonitoredCall":{"ExpectedArrivalTime":"2025-12-31T19:04:00.000-05:00",
        "AimedArrivalTime":"2025-12-31T19:03:30.000-05:00","Extensions":{"Distances":{"StopsFromCall":1}}}}},
      {"MonitoredVehicleJourney":{"MonitoredCall":{"ExpectedArrivalTime":"2025-12-31T19:09:00.000-05:00",
        "Extensions":{"Distances":{"StopsFromCall":2}}}}},
      {"MonitoredVehicleJourney":{"MonitoredCall":{"AimedArrivalTime":"2025-12-31T19:30:00.000-05:00"}}}
    ]}]}}}
    """

    func testTheDirectSIRIReplyShowsDeparturesTowardTheReportedDestination() {
        let board = NearbyTransit.busBoard(Data(Self.directSIRI.utf8), line: "M15+", now: now)
        XCTAssertEqual(board, .received(now, [
            .init(line: "M15+", destination: .toward("SELECT BUS SOUTH FERRY"), time: now.addingTimeInterval(240)),
            .init(line: "M15+", destination: .toward("SELECT BUS SOUTH FERRY"), time: now.addingTimeInterval(540)),
        ]))
    }

    func testTheProxyTrimmedReplyStillShowsDepartures() {
        // Fetched a few seconds ago: with no reply timestamp the fetch time stands in.
        let board = NearbyTransit.busBoard(Data(Self.proxyTrimmed.utf8), line: "M15+", now: now)
        XCTAssertEqual(board, .received(now, [
            .init(line: "M15+", destination: nil, time: now.addingTimeInterval(240)),
            .init(line: "M15+", destination: nil, time: now.addingTimeInterval(540)),
        ]), "the scheduled-only visit is left out; the two live ones show with no destination")
        XCTAssertEqual(board.current(at: now.addingTimeInterval(181)), .stale, "an unrefreshed board still ages out")
    }

    func testOneBusWithAnOldPositionDropsOnlyThatBus() {
        func board(recorded first: String, _ second: String) -> NearbyTransit.Board {
            let data = Data("""
            {"Siri":{"ServiceDelivery":{"ResponseTimestamp":"2026-01-01T00:00:00Z","StopMonitoringDelivery":[{"MonitoredStopVisit":[
              {"RecordedAtTime":"\(first)","MonitoredVehicleJourney":{"Monitored":true,"DestinationName":["Pier"],
                "MonitoredCall":{"ExpectedArrivalTime":"2026-01-01T00:02:00Z"}}},
              {"RecordedAtTime":"\(second)","MonitoredVehicleJourney":{"Monitored":true,"DestinationName":["Pier"],
                "MonitoredCall":{"ExpectedArrivalTime":"2026-01-01T00:05:00Z"}}}
            ]}]}}}
            """.utf8)
            return NearbyTransit.busBoard(data, line: "M42", now: now)
        }
        XCTAssertEqual(board(recorded: "2025-12-31T23:55:00Z", "2025-12-31T23:59:50Z"),
                       .received(now, [.init(line: "M42", destination: .toward("Pier"), time: now.addingTimeInterval(300))]),
                       "the bus last seen five minutes ago goes; the board and the other bus stay current")
        XCTAssertEqual(board(recorded: "2025-12-31T23:55:00Z", "2025-12-31T23:54:00Z"), .stale,
                       "when every listed bus is out of date, the board says so")
    }

    func testVisitsThatCantBeReadAreUnavailableNotAnEmptyStop() {
        let unreadable = Data("""
        {"Siri":{"ServiceDelivery":{"ResponseTimestamp":"2026-01-01T00:00:00Z","StopMonitoringDelivery":[{"MonitoredStopVisit":[
          {"MonitoredVehicleJourney":{"DestinationName":"Pier"}},
          {"MonitoredVehicleJourney":{"MonitoredCall":{"ExpectedArrivalTime":"soon"}}},
          {"RecordedAtTime":"2026-01-01T00:00:00Z"}
        ]}]}}}
        """.utf8)
        XCTAssertEqual(NearbyTransit.busBoard(unreadable, line: "M42", now: now), .unavailable)
        let none = Data(#"{"Siri":{"ServiceDelivery":{"StopMonitoringDelivery":[{"MonitoredStopVisit":[]}]}}}"#.utf8)
        XCTAssertEqual(NearbyTransit.busBoard(none, line: "M42", now: now), .received(now, []), "no buses due is a real answer")
        let error = Data(#"{"Siri":{"ServiceDelivery":{"StopMonitoringDelivery":[{"ErrorCondition":{"OtherError":{"ErrorText":"No such stop"}}}]}}}"#.utf8)
        XCTAssertEqual(NearbyTransit.busBoard(error, line: "M42", now: now), .unavailable)
    }

    func testEveryDestinationNameShapeDecodesAndNoneBreaksTheRideETA() throws {
        func parsed(_ name: String) throws -> (NearbyTransit.Board, Int?) {
            let data = Data("""
            {"Siri":{"ServiceDelivery":{"ResponseTimestamp":"2026-01-01T00:00:00Z","StopMonitoringDelivery":[{"MonitoredStopVisit":[
              {"MonitoredVehicleJourney":{"DestinationName":\(name),"MonitoredCall":{"ExpectedArrivalTime":"2026-01-01T00:02:00Z"}}}
            ]}]}}}
            """.utf8)
            let arrivals = try XCTUnwrap(MTABusRealtimeService.arrivals(from: data, now: now), "ride ETA decode failed for \(name)")
            return (NearbyTransit.busBoard(data, line: "M42", now: now), arrivals.count)
        }
        func toward(_ name: String?) -> NearbyTransit.Board {
            .received(now, [.init(line: "M42", destination: name.map(NearbyTransit.Prediction.Destination.toward), time: now.addingTimeInterval(120))])
        }
        for (shape, expected) in [(#""Pier""#, "Pier"), (#"["Pier"]"#, "Pier"), (#"["", " Pier "]"#, "Pier"),
                                  (#"[{"lang":"EN","value":"Pier"}]"#, "Pier"), ("[]", nil), ("null", nil), ("42", nil)] {
            let (board, rideArrivals) = try parsed(shape)
            XCTAssertEqual(board, toward(expected), shape)
            XCTAssertEqual(rideArrivals, 1, shape)
        }
    }
}
