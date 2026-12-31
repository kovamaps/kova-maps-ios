import CoreLocation
import XCTest
@testable import Waypoint

/// #215: the bus a rider is waiting for, on the map and on the card.
@MainActor
final class LiveBusTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_767_225_600) // 2025-12-31T19:00:00-05:00

    private func bus(_ id: String = "1", _ latitude: Double = 40.78, _ longitude: Double = -73.95, age: TimeInterval = 0) -> LiveBus {
        LiveBus(id: id, coordinate: .init(latitude: latitude, longitude: longitude), heading: nil, recordedAt: now.addingTimeInterval(-age))
    }

    private func visit(_ id: String, at place: String?, age: TimeInterval = 10, monitored: Bool = true) -> String {
        let location = place.map { #""VehicleLocation":\#($0),"# } ?? ""
        return """
        {"MonitoredVehicleJourney":{"Monitored":\(monitored),\(location)"Bearing":235.0,"VehicleRef":"\(id)",
        "MonitoredCall":{"ExpectedArrivalTime":"2025-12-31T19:04:00.000-05:00","NumberOfStopsAway":3}},
        "RecordedAtTime":"\(Formatters.iso8601.string(from: now.addingTimeInterval(-age)))"}
        """
    }

    private func feed(_ visits: [String]) -> Data {
        Data(#"{"Siri":{"ServiceDelivery":{"StopMonitoringDelivery":[{"MonitoredStopVisit":[\#(visits.joined(separator: ","))]}]}}}"#.utf8)
    }

    // MARK: Reading the feed

    func testReadsWhereABusIsAndWhichWayItFaces() throws {
        let buses = MTABusRealtimeService.buses(from: Data(NearbyTransitTests.directSIRI.utf8), now: now)
        XCTAssertEqual(buses.map(\.id), ["MTA NYCT_6015"], "the second bus says no position")
        let first = try XCTUnwrap(buses.first)
        XCTAssertEqual(first.coordinate.latitude, 40.78)
        XCTAssertEqual(first.coordinate.longitude, -73.95)
        XCTAssertEqual(try XCTUnwrap(first.heading), 215, accuracy: 0.01, "down 2nd Avenue")
    }

    func testLeavesOutBusesItCannotPlace() {
        let here = #"{"Latitude":40.78,"Longitude":-73.95}"#
        let buses = MTABusRealtimeService.buses(from: feed([
            visit("old", at: here, age: 121), visit("scheduled", at: here, monitored: false),
            visit("zero", at: #"{"Latitude":0,"Longitude":0}"#), visit("nowhere", at: nil),
            visit("half", at: #"{"Latitude":40.78}"#), visit("good", at: here), visit("good", at: here),
        ]), now: now)
        XCTAssertEqual(buses.map(\.id), ["good"])
        XCTAssertTrue(MTABusRealtimeService.buses(from: Data(NearbyTransitTests.proxyTrimmed.utf8), now: now).isEmpty,
                      "an older proxy sends no positions, so nothing is drawn")
        XCTAssertTrue(MTABusRealtimeService.buses(from: Data("no".utf8), now: now).isEmpty)
    }

    func testStopsAwayIsReadWhereVersionTwoPutsIt() {
        let arrivals = MTABusRealtimeService.arrivals(from: feed([visit("a", at: nil)]), now: now)
        XCTAssertEqual(arrivals?.map(\.stopsAway), [3])
    }

    func testATimetableOrAnOldReportIsNotCalledLive() {
        func isLive(_ visit: String) -> Bool? { MTABusRealtimeService.arrivals(from: feed([visit]), now: now)?.first?.isLive }
        XCTAssertEqual(isLive(visit("a", at: nil)), true)
        XCTAssertEqual(isLive(visit("a", at: nil, monitored: false)), false)
        XCTAssertEqual(isLive(visit("a", at: nil, age: 121)), false)
        XCTAssertEqual(isLive(visit("a", at: nil).replacingOccurrences(of: "ExpectedArrivalTime", with: "AimedArrivalTime")), false)
    }

    func testABusOnItsLastTripIsTimedButNotDrawn() {
        let here = #"{"Latitude":40.746,"Longitude":-73.972}"#
        let earlier = feed([visit("a", at: here).replacingOccurrences(of: #""Bearing""#, with: #""ProgressStatus":["layover","prevTrip"],"Bearing""#)])
        XCTAssertTrue(MTABusRealtimeService.buses(from: earlier, now: now).isEmpty)
        XCTAssertEqual(MTABusRealtimeService.arrivals(from: earlier, now: now)?.map(\.stopsAway), [nil])
    }

    func testAStopBothWaysShareGivesOnlyTheRidersWay() {
        let here = #"{"Latitude":40.746,"Longitude":-73.972}"#
        let both = feed(["0", "1"].map { way in
            visit(way, at: here).replacingOccurrences(of: #""Bearing""#, with: #""DirectionRef":"\#(way)","Bearing""#)
        })
        XCTAssertEqual(MTABusRealtimeService.buses(from: both, direction: "1", now: now).map(\.id), ["1"])
        XCTAssertEqual(MTABusRealtimeService.arrivals(from: both, direction: "1", now: now)?.count, 1)
        XCTAssertEqual(MTABusRealtimeService.buses(from: both, now: now).count, 2)
    }

    func testBusTimeBearingsBecomeCompassHeadings() {
        for (east, north) in [(0.0, 90.0), (90, 0), (180, 270), (270, 180), (235, 215)] {
            XCTAssertEqual(LiveBus.compass(fromEast: east), north, accuracy: 0.001)
        }
    }

    // MARK: Keeping it honest

    func testBusesOutliveAChangeOfStopButNotOfLineOrSilence() {
        let service = MTABusRealtimeService()
        service.accept([], buses: [bus()], key: "M15|a", request: service.beginRequest(key: "M15|a"))
        XCTAssertEqual(service.buses.count, 1)
        _ = service.beginRequest(key: "M15|b")
        XCTAssertEqual(service.buses.count, 1, "boarding asks about another stop of the same line")
        service.dropStale(now: now.addingTimeInterval(119))
        XCTAssertEqual(service.buses.count, 1)
        service.dropStale(now: now.addingTimeInterval(121))
        XCTAssertTrue(service.buses.isEmpty)

        service.accept([], buses: [bus()], key: "M15|b", request: service.beginRequest(key: "M15|b"))
        _ = service.beginRequest(key: "M14A|c")
        XCTAssertTrue(service.buses.isEmpty)
    }

    func testTurningBackOnTheSameLineClearsTheBuses() {
        let service = MTABusRealtimeService()
        service.accept([], buses: [bus()], key: "M15|a|1", request: service.beginRequest(key: "M15|a|1"))
        _ = service.beginRequest(key: "M15|b|1")
        XCTAssertEqual(service.buses.count, 1, "the same way, from the stop to the exit")
        _ = service.beginRequest(key: "M15|c|0")
        XCTAssertTrue(service.buses.isEmpty, "these go the other way")
    }

    func testTheCardAndItsSheetAskOnceBetweenThem() async {
        actor Desk {
            var asked = 0
            func answer(_ data: Data) async -> GoogleProxy.BusAnswer? {
                asked += 1
                try? await Task.sleep(for: .milliseconds(50))
                return .init(data: data)
            }
        }
        let answers = MTABusRealtimeService.Answers(), desk = Desk(), reply = feed([])
        async let card = answers.answer(about: "M15|a", visits: 4) { await desk.answer(reply) }
        async let sheet = answers.answer(about: "M15|a", visits: 4) { await desk.answer(reply) }
        let both = await [card, sheet]
        XCTAssertEqual(both.map { $0?.data }, [reply, reply])
        var asked = await desk.asked
        XCTAssertEqual(asked, 1, "both at once")
        _ = await answers.answer(about: "M15|b", visits: 10) { await desk.answer(reply) }
        _ = await answers.answer(about: "M15|a", visits: 4) { await desk.answer(reply) }
        asked = await desk.asked
        XCTAssertEqual(asked, 2, "another stop doesn't push the first one's answer out")
        _ = await answers.answer(about: "M15|a", visits: 4, now: { Date().addingTimeInterval(30) }) { await desk.answer(reply) }
        asked = await desk.asked
        XCTAssertEqual(asked, 3, "30 seconds on it is asked again")
        _ = await answers.answer(about: "M15|c", visits: 4) { await desk.answer(Data("no".utf8)) }
        _ = await answers.answer(about: "M15|c", visits: 4) { await desk.answer(reply) }
        asked = await desk.asked
        XCTAssertEqual(asked, 5, "an error isn't kept")
    }

    func testAShortAnswerLandingLateDoesNotReplaceTheLongerOne() async {
        let answers = MTABusRealtimeService.Answers(), short = feed([]), long = feed([visit("a", at: nil)])
        let started = expectation(description: "the short one is on its way")
        let (gate, open) = AsyncStream<Void>.makeStream()
        let first = Task {
            await answers.answer(about: "M15|a", visits: 4) {
                started.fulfill()
                for await _ in gate { break }
                return .init(data: short)
            }
        }
        await fulfillment(of: [started], timeout: 5)
        _ = await answers.answer(about: "M15|a", visits: 10) { .init(data: long) }
        open.yield()
        let late = await first.value
        XCTAssertEqual(late?.data, short)
        let kept = await answers.answer(about: "M15|a", visits: 10) { XCTFail("asked again"); return nil }
        XCTAssertEqual(kept?.data, long)
    }

    /// The proxy shares an answer for 30 s; the app must not hold it for another 29.
    func testAProxyAnswerIsReusedOnlyWhileTheServerWouldRepeatIt() async {
        let answers = MTABusRealtimeService.Answers(), reply = feed([]), start = now
        _ = await answers.answer(about: "M15|a", visits: 4, now: { start }) { .init(data: reply, freshFor: 12) }
        let shared = await answers.answer(about: "M15|a", visits: 4, now: { start.addingTimeInterval(5) }) { XCTFail("asked again"); return nil }
        XCTAssertEqual(shared, .init(data: reply, freshFor: 7), "the second screen polls when the first does")
        let next = await answers.answer(about: "M15|a", visits: 4, now: { start.addingTimeInterval(12) }) { .init(data: reply, freshFor: 30) }
        XCTAssertEqual(next?.freshFor, 30)
        _ = await answers.answer(about: "M15|b", visits: 4, now: { start }) { .init(data: reply, freshFor: 0) }
        let again = await answers.answer(about: "M15|b", visits: 4, now: { start }) { .init(data: reply, freshFor: 30) }
        XCTAssertEqual(again?.freshFor, 30, "a no-store answer isn't kept")
    }

    func testEachPollLandsJustAfterTheAnswerRunsOut() {
        func freshFor(_ header: String?) -> TimeInterval { GoogleProxy.BusAnswer.freshFor(cacheControl: header) }
        XCTAssertEqual(freshFor("private, max-age=12"), 12)
        XCTAssertEqual(freshFor("private, max-age=0"), 0)
        XCTAssertEqual(freshFor("no-store"), 0, "under a second left, not an answer to keep")
        XCTAssertEqual(freshFor("max-age=3600"), 30)
        for header in [nil, "private", "max-age=soon", "max-age=nan"] { XCTAssertEqual(freshFor(header), 29) }

        XCTAssertEqual(MTABusRealtimeService.pollDelay(freshFor: 12), 13)
        XCTAssertEqual(MTABusRealtimeService.pollDelay(freshFor: 0), 10, "never a burst")
        XCTAssertEqual(MTABusRealtimeService.pollDelay(freshFor: 29), 30, "a direct call: the MTA's limit")
        XCTAssertEqual(MTABusRealtimeService.pollDelay(freshFor: nil), 30, "no answer")
    }

    /// Back from the lock screen with no signal: the old buses go at once, not after the request fails.
    func testFollowingClearsOldBusesBeforeItAsks() async {
        let service = MTABusRealtimeService(proxy: GoogleProxy.directTest)
        let old = LiveBus(id: "1", coordinate: .init(latitude: 40.78, longitude: -73.95), heading: nil, recordedAt: Date().addingTimeInterval(-300))
        service.accept([], buses: [old], key: "M15|MTA_1|1", request: service.beginRequest(key: "M15|MTA_1|1"))
        let following = Task { await service.follow(.init(line: "M15", stopID: "not a stop", direction: "1", visits: 4)) }
        for _ in 0..<200 where !service.buses.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(service.buses.isEmpty, "well before the first 10-second sweep")
        following.cancel()
        await following.value
    }

    func testAnAnswerAfterTheTripEndedIsDropped() {
        let service = MTABusRealtimeService()
        let request = service.beginRequest(key: "M15|a")
        service.stop()
        service.accept([], buses: [bus()], key: "M15|a", request: request)
        XCTAssertTrue(service.buses.isEmpty)
    }

    // MARK: Asking about the right stop

    func testSelectBusAndLocalAreDifferentLines() throws {
        XCTAssertEqual(MTASubwayData.busRoute(for: "M15"), "M15")
        for name in ["M15+", "M15-SBS", "M15 SBS"] { XCTAssertEqual(MTASubwayData.busRoute(for: name), "M15-SBS") }
        XCTAssertNil(MTASubwayData.busRoute(for: "Q"), "a subway line")
        XCTAssertNil(MTASubwayData.busRoute(for: "501"))

        let url = try XCTUnwrap(GoogleProxy.directTest.directBusArrivalsRequest(line: "M15-SBS", stopID: "401921", maxVisits: 50).url)
        XCTAssertTrue(url.absoluteString.contains("NYCT_M15%2B"), "a bare plus is read as a space")
        XCTAssertTrue(url.absoluteString.contains("MaximumStopVisits=12"))
    }

    private func step(_ route: RouteOption) throws -> TransitStep { try XCTUnwrap(route.transitSteps.first) }

    func testTheWatchFollowsTheRiderFromTheirStopToTheirExit() throws {
        let ride = try step(DebugTrips.Transit.bus())
        let stops = try XCTUnwrap(MTASubwayData.rideStops(line: "M15", from: "2 AV/E 89 ST", to: "2 AV/E 28 ST"))
        let waiting = try XCTUnwrap(TransitGuidanceCard.busWatch(boarding: ride, riding: nil))
        XCTAssertEqual(waiting, .init(line: "M15", stopID: try XCTUnwrap(stops.first).id, direction: "1", visits: 4))
        let riding = try XCTUnwrap(TransitGuidanceCard.busWatch(boarding: nil, riding: ride))
        XCTAssertEqual(riding, .init(line: "M15", stopID: try XCTUnwrap(stops.last).id, direction: "1", visits: 10))
        XCTAssertNil(TransitGuidanceCard.busWatch(boarding: nil, riding: nil))
        XCTAssertNil(TransitGuidanceCard.busWatch(boarding: try step(DebugTrips.Transit.route()), riding: nil), "a train")
    }

    func testARideIsFoundByWhereItsStopsAreInOneDirectionOnly() throws {
        let stops = try XCTUnwrap(MTASubwayData.rideStops(line: "M15", from: "2 AV/E 89 ST", to: "2 AV/E 28 ST"))
        let first = try XCTUnwrap(stops.first), last = try XCTUnwrap(stops.last)
        let found = MTASubwayData.busRide(line: "M15", from: "Anything", to: "Else", departure: first.coordinate, arrival: last.coordinate)
        XCTAssertEqual(found, .init(line: "M15", boarding: first.id, exit: last.id, direction: "1"))
        XCTAssertNil(MTASubwayData.busRide(line: "M15", from: "Anything", to: "Else", departure: last.coordinate, arrival: first.coordinate),
                     "the M15 comes back up 1st Avenue")
    }

    func testBundledBusStopsReadAsSigns() throws {
        XCTAssertEqual(try step(DebugTrips.Transit.bus()).stopName("2 AV/E 87 ST"), "2 Av & E 87 St")
        XCTAssertEqual(try step(DebugTrips.Transit.route()).stopName("Jefferson St"), "Jefferson St")
    }

    // MARK: On the map

    func testOnlyANearbyBusIsFramedWithTheRider() {
        let here = CLLocationCoordinate2D(latitude: 40.78, longitude: -73.95)
        XCTAssertNotNil(TransitLegFraming.approaching([bus("a", 40.79)], to: here))
        XCTAssertNil(TransitLegFraming.approaching([bus("a", 40.80), bus("b", 40.781)], to: here), "the next bus, not a later one")
        XCTAssertNil(TransitLegFraming.approaching([bus()], to: nil))
        XCTAssertNil(TransitLegFraming.approaching([], to: here))
    }

    func testABusGlidesRoundTheCornerItsRideTurns() {
        let start = CLLocationCoordinate2D(latitude: 40.780, longitude: -73.950)
        let corner = CLLocationCoordinate2D(latitude: 40.776, longitude: -73.950)
        let end = CLLocationCoordinate2D(latitude: 40.776, longitude: -73.945)
        let path = TransitPath([start, corner, end])
        let from = CLLocationCoordinate2D(latitude: 40.778, longitude: -73.950), to = CLLocationCoordinate2D(latitude: 40.776, longitude: -73.9474)
        let glide = LiveBusGlide(from: from, to: to, path: path)
        XCTAssertEqual(glide.place(at: 0).latitude, from.latitude, accuracy: 1e-6)
        XCTAssertEqual(glide.place(at: 1).longitude, to.longitude, accuracy: 1e-9)
        let middle = glide.place(at: 0.5)
        XCTAssertLessThan(path.nearest(to: middle)?.offset ?? .infinity, 2, "stays on the street")

        let straight = LiveBusGlide(from: from, to: to, path: TransitPath([]))
        XCTAssertEqual(straight.place(at: 0.5).latitude, (from.latitude + to.latitude) / 2, accuracy: 1e-6)
    }

    func testAFarCorrectionJumps() {
        let glide = LiveBusGlide(from: .init(latitude: 40.70, longitude: -73.95), to: .init(latitude: 40.78, longitude: -73.95), path: TransitPath([]))
        XCTAssertTrue(glide.isJump)
        XCTAssertEqual(glide.place(at: 0).latitude, 40.78)
    }
}
