import CoreLocation
import XCTest
@testable import Waypoint

@MainActor
final class ConnectionPredictionsTests: XCTestCase, MTAFeedFixture {
    private actor Requests {
        var urls: [URL] = []
        func record(_ url: URL) { urls.append(url) }
    }

    private func step(_ line: String = "A", from: String = "Chambers St", to: String = "Fulton St",
                      board: Double = 60, arrival: Double = 600) -> TransitStep {
        TransitStep(lineName: line, lineShortName: nil, vehicle: "SUBWAY", departureStop: from, arrivalStop: to,
                    numStops: nil, headsign: nil, color: nil,
                    departureISO: now.addingTimeInterval(board).ISO8601Format(),
                    arrivalISO: now.addingTimeInterval(arrival).ISO8601Format(),
                    departureCoordinate: CLLocationCoordinate2D(latitude: 40.71, longitude: -74.01))
    }

    private func route(_ steps: [TransitStep]) -> RouteOption {
        RouteOption(coordinates: [], travelTime: 1800, distanceMeters: 1000, summary: "Test", transitSteps: steps)
    }

    private var itinerary: RouteOption {
        route([step(), step("C", from: "Fulton St", to: "High St", board: 900, arrival: 1200)])
    }

    private func train(_ id: String = "planned", board: Double? = 60, arrival: Double = 600,
                       day: String = "20261212") -> [UInt8] {
        let stops = board.map { [stop("A36S", departs: $0)] } ?? []
        return trip(route: "A", stops: stops + [stop("A38S", departs: nil, arrives: arrival)], id: id, day: day)
    }

    private func load(_ option: RouteOption, _ trips: [[UInt8]], after: Double = 0,
                      age: Double = 0, previous: ConnectionPredictions = .init()) async -> ConnectionPredictions {
        let data = feed(headerAge: age - after, trips: trips)
        return await ConnectionPredictions.load(option, previous: previous, now: now.addingTimeInterval(after)) { _ in data }
    }

    func testOneRequestPerFeedAndIndependentResultsForSharedFeed() async throws {
        let a = step(), c = step("C", from: "Fulton St", to: "High St", board: 900)
        let j = step("J", from: "Myrtle Av", to: "Fulton St", board: 1800)
        let data = feed(headerAge: 5, trips: [
            train(), trip(route: "C", stops: [stop("A38S", departs: 910), stop("A40S", departs: 1100)])
        ])
        let requests = Requests()
        let ace = try XCTUnwrap(MTARealtimeService.feedURL(routeID: "A"))
        let jz = try XCTUnwrap(MTARealtimeService.feedURL(routeID: "J"))
        let result = await ConnectionPredictions.load(route([a, c, j]), now: now) { url in
            await requests.record(url)
            return url == ace ? data : nil
        }
        let urls = await requests.urls
        XCTAssertEqual(urls.count, 2)
        XCTAssertEqual(Set(urls), [ace, jz])
        XCTAssertEqual(result[a.id]?.arrival, now.addingTimeInterval(600))
        XCTAssertEqual(result[c.id]?.board, now.addingTimeInterval(910))
        XCTAssertNil(result[j.id])
    }

    func testRequestWindowIncludesOnboardRideButExcludesFinishedAndDistantRides() async {
        let requests = Requests()
        let option = route([step(board: -121, arrival: -1), step(board: 3601, arrival: 4500)])
        let finishedTransfer = route([step(board: -900, arrival: -300), step(board: -200, arrival: 300)])
        for excluded in [option, finishedTransfer, route([step()])] {
            _ = await ConnectionPredictions.load(excluded, now: now) { url in
                await requests.record(url)
                return nil
            }
        }
        let urls = await requests.urls
        XCTAssertTrue(urls.isEmpty)
        for offset in [-600.0, -120, 3600] {
            let ride = step(board: offset, arrival: offset + 900)
            let result = await load(route([ride, step()]), [train(board: offset, arrival: offset + 900)])
            XCTAssertEqual(result[ride.id]?.board, now.addingTimeInterval(offset))
        }
    }

    func testFirstMatchRequiresUniqueOrderedFreshDepartureInInclusiveWindow() async {
        let option = itinerary, id = option.transitSteps[0].id
        for offset in [-60.0, 180] {
            let result = await load(option, [train(board: offset)])
            XCTAssertEqual(result[id]?.board, now.addingTimeInterval(offset))
        }
        let board = stop("A36S", departs: 60), exit = stop("A38S", departs: 620, arrives: 600)
        let skipped = field(2, field(4, "A38S") + field(5, 1))
        for trips in [[train(board: -61)], [train(board: 181)], [train(), train("other")],
                      [trip(route: "C", stops: [board, exit])], [trip(route: "A", stops: [exit, board])],
                      [trip(route: "A", stops: [board, skipped])], [train(board: nil)],
                      [trip(route: "A", stops: [stop("A36S", departs: nil, arrives: 60), exit])],
                      [trip(route: "A", stops: [board, exit], assigned: false)],
                      [trip(route: "A", stops: [board, exit], cancelled: true)]] {
            let result = await load(option, trips)
            XCTAssertNil(result[id])
        }
        for age in [-31.0, -30, 180, 181] {
            let result = await load(option, [train()], age: age)
            XCTAssertEqual(result[id] != nil, (-30...180).contains(age))
        }
    }

    func testPinnedTripWinsBeforeBoardingEvenWhenDelayedOutsideWindow() async {
        let option = itinerary, id = option.transitSteps[0].id
        let first = await load(option, [train()])
        let earlier = train("other", board: 40, arrival: 400)
        for board in [100.0, 300] {
            let result = await load(option, [earlier, train(board: board, arrival: 850)], after: 10, previous: first)
            XCTAssertEqual(result[id]?.arrival, now.addingTimeInterval(850))
            XCTAssertEqual(result[id]?.board, now.addingTimeInterval(board))
        }
        let missing = await load(option, [earlier, train(day: "20261213")], after: 15, previous: first)
        XCTAssertEqual(missing[id]?.arrival, first[id]?.arrival)
        XCTAssertEqual(missing[id]?.asOf, now)
    }

    func testEarlyDepartureAndFailedRefreshKeepSameTrainUntilStaleThenRecoverByID() async {
        let option = itinerary, id = option.transitSteps[0].id
        let first = await load(option, [train()])
        let early = await load(option, [train(board: nil, arrival: 650)], after: 30, previous: first)
        XCTAssertEqual(early[id]?.arrival, now.addingTimeInterval(650))
        var last = early
        for payload in [nil, Data("bad feed".utf8), feed(headerAge: 500, trips: [train()])] as [Data?] {
            last = await ConnectionPredictions.load(option, previous: last, now: now.addingTimeInterval(120)) { _ in payload }
            XCTAssertEqual(last[id]?.asOf, now.addingTimeInterval(30))
        }
        let stale = await load(option, [], after: 211, previous: last)
        XCTAssertNil(stale[id])
        let recovered = await load(option, [train("other"), train(board: nil, arrival: 690)], after: 240, previous: stale)
        XCTAssertEqual(recovered[id]?.arrival, now.addingTimeInterval(690))
    }

    func testIncompleteAndOlderUpdatesCannotEraseOrRefreshAnArrivalDuringTheWalk() async {
        let option = itinerary, id = option.transitSteps[0].id
        let first = await load(option, [train(board: 60, arrival: 140)], after: 90)
        let partial = trip(route: "A", stops: [stop("A38S", departs: 160)], id: "planned")
        let next = await load(option, [partial], after: 110, previous: first)
        XCTAssertEqual(next[id]?.arrival, now.addingTimeInterval(140))
        XCTAssertEqual(next[id]?.asOf, now.addingTimeInterval(90))
        let older = await load(option, [train(board: nil, arrival: 400)], after: 120, age: 60, previous: next)
        XCTAssertEqual(older[id]?.arrival, next[id]?.arrival)
        let walking = await load(option, [], after: 220, previous: older)
        XCTAssertEqual(walking[id]?.arrival, now.addingTimeInterval(140))
        let expired = await load(option, [], after: 271, previous: walking)
        XCTAssertNil(expired[id])
    }

    func testExpressContinuationRequiresSameServiceDayAndTrip() async {
        let ride = step("6", from: "3 Av-138 St", to: "125 St", board: -10)
        let option = route([ride, step()])
        let exit = stop("621S", departs: nil, arrives: 300)
        let first = await load(option, [trip(route: "6X", stops: [stop("619S", departs: -10), exit], id: "A")])
        XCTAssertEqual(first[ride.id]?.arrival, now.addingTimeInterval(300))
        let later = stop("621S", departs: nil, arrives: 400)
        let other = await load(option, [trip(route: "6X", stops: [later], id: "B"),
                                        trip(route: "6X", stops: [later], id: "A", day: "20261213")],
                               after: 30, previous: first)
        XCTAssertEqual(other[ride.id]?.asOf, now)
        let same = await load(option, [trip(route: "6X", stops: [later], id: "A")], after: 60, previous: other)
        XCTAssertEqual(same[ride.id]?.arrival, now.addingTimeInterval(400))
    }

    func testExplicitWithdrawalOverridesFreshPredictionWithoutRepinning() async {
        let option = itinerary, id = option.transitSteps[0].id
        let first = await load(option, [train()])
        for withdrawn in [trip(route: "A", stops: [], id: "planned", cancelled: true),
                          trip(route: "A", stops: [], id: "planned", assigned: false),
                          trip(route: "A", stops: [field(2, field(4, "A38S") + field(5, 1))], id: "planned")] {
            let result = await load(option, [withdrawn], after: 10, previous: first)
            XCTAssertNil(result[id])
            let next = await load(option, [train("other")], after: 20, previous: result)
            XCTAssertNil(next[id])
        }
    }

    func testCancellationDoesNotPublishPartialOrCachedResults() async {
        let option = itinerary, id = option.transitSteps[0].id
        let first = await load(option, [train()])
        let (started, signal) = AsyncStream<Void>.makeStream()
        let task = Task {
            defer { signal.finish() }
            return await ConnectionPredictions.load(option, previous: first, now: now) { _ in
                signal.yield()
                try? await Task.sleep(for: .seconds(5))
                return nil
            }
        }
        for await _ in started { break }
        task.cancel()
        let result = await task.value
        XCTAssertNil(result[id])
    }
}
