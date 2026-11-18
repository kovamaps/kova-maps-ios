import CoreLocation
import XCTest
@testable import Waypoint

final class RouteRoadMatcherTests: XCTestCase {
    /// A straight line north, `count` points `step` metres apart, `east` metres east of 28.6, -81.8.
    private func line(_ count: Int, step: Double = 50, east: Double = 0) -> [CLLocationCoordinate2D] {
        (0..<count).map { i in
            CLLocationCoordinate2D(latitude: 28.6 + Double(i) * step / 111_320,
                                   longitude: -81.8 + east / (111_320 * cos(28.6 * .pi / 180)))
        }
    }

    func testSamplesKeepEndsAndSpacing() {
        let samples = RouteRoadMatcher.samples(of: line(100))
        XCTAssertEqual(samples.first, 0)
        XCTAssertEqual(samples.last, 99)
        // 50 m apart, a sample every 150 m: every third or fourth point (rounding).
        XCTAssertTrue((3...4).contains(samples[1]))
    }

    func testChunksOverlapAndBreakAtStops() {
        let chunks = RouteRoadMatcher.chunks(of: Array(0..<250))
        XCTAssertEqual(chunks.count, 3)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= RouteRoadMatcher.maxCoordinates })
        XCTAssertEqual(chunks[0].last, chunks[1].first)
        let withStop = RouteRoadMatcher.chunks(of: Array(0..<50), breakingAt: [20])
        XCTAssertEqual(withStop.map { $0.last }, [20, 49])
    }

    func testAcceptsTheOtherCarriagewayButNotADetour() {
        let apple = line(60)
        // The same road 20 m over, as on the Turnpike: used.
        XCTAssertTrue(RouteRoadMatcher.accepts(line(60, east: 20), against: apple))
        // An out-and-back inside the corridor: refused.
        let backtrack = Array(line(40)) + Array(line(40).reversed().prefix(10)) + Array(line(60).suffix(30))
        XCTAssertFalse(RouteRoadMatcher.accepts(backtrack, against: apple))
        // A turn Apple announces that the match does not pass: refused.
        let turn = CLLocationCoordinate2D(latitude: apple[30].latitude, longitude: apple[30].longitude)
        XCTAssertFalse(RouteRoadMatcher.accepts(line(60, east: 30), against: apple, maneuvers: [turn]))
        XCTAssertTrue(RouteRoadMatcher.accepts(line(60, east: 20), against: apple, maneuvers: [turn]))
        // A parallel street 80 m over: refused.
        XCTAssertFalse(RouteRoadMatcher.accepts(line(60, east: 80), against: apple))
        // Half the stretch missing: refused.
        XCTAssertFalse(RouteRoadMatcher.accepts(line(30), against: apple))
    }

    func testReplacingCoordinatesKeepsIdAndFindsStops() throws {
        var route = RouteOption(coordinates: line(10), travelTime: 60, distanceMeters: 450, summary: "", transitSteps: [])
        route.stopIndices = [4]
        let moved = try XCTUnwrap(route.replacingCoordinates(with: line(19, step: 25)))
        XCTAssertEqual(moved.id, route.id)
        XCTAssertEqual(moved.stopIndices, [8])
    }

    func testTurnsArePutOnTheNewLine() throws {
        var route = RouteOption(coordinates: line(3, step: 500), travelTime: 60, distanceMeters: 1000, summary: "", transitSteps: [])
        route.steps = [RouteStep(instruction: "Turn", distanceMeters: 300)]
        // A turn 300 m along, between two vertices 500 m apart, on a line 20 m over.
        route.steps[0].startCoordinate = line(2, step: 300)[1]
        let moved = try XCTUnwrap(route.replacingCoordinates(with: line(3, step: 500, east: 20)))
        let start = moved.steps[0].startCoordinate!
        XCTAssertTrue(moved.coordinates.contains { RouteRoadMatcher.distance($0, start) < 0.01 }, "a vertex of its own")
        XCTAssertEqual(RouteRoadMatcher.distance(start, line(2, step: 300, east: 20)[1]), 0, accuracy: 0.5)
    }

    func testURLHasOneRadiusPerPoint() {
        let url = RouteRoadMatcher.url(for: line(3), token: "pk.test")?.absoluteString ?? ""
        XCTAssertTrue(url.contains("radiuses=35;35;35"))
        XCTAssertTrue(url.contains("tidy=false"))
        XCTAssertNil(RouteRoadMatcher.url(for: line(101), token: "pk.test"))
    }
}

extension RouteRoadMatcherTests {
    func testSpurIsRefused() {
        let apple = (0..<60).map { CLLocationCoordinate2D(latitude: 28.6 + Double($0) * 50 / 111_320, longitude: -81.8) }
        // Up the road, 25 m into a side street and back, then on.
        let k = 111_320 * cos(28.6 * .pi / 180)
        var spur = Array(apple.prefix(30))
        spur.append(CLLocationCoordinate2D(latitude: apple[29].latitude, longitude: -81.8 + 25 / k))
        spur.append(apple[29])
        spur.append(contentsOf: apple.suffix(30))
        XCTAssertFalse(RouteRoadMatcher.accepts(spur, against: apple))
    }

    func testDensifyKeepsVertexPlaces() {
        let line = (0..<3).map { CLLocationCoordinate2D(latitude: 28.6 + Double($0) * 600 / 111_320, longitude: -81.8) }
        let (points, map) = RouteRoadMatcher.densifiedKeepingVertices(line, every: 150)
        XCTAssertEqual(map, [0, 4, 8])
        XCTAssertEqual(points.count, 9)
    }
}

extension RouteRoadMatcherTests {
    private func north(_ count: Int, east: Double = 0) -> [CLLocationCoordinate2D] {
        (0..<count).map { CLLocationCoordinate2D(latitude: 28.6 + Double($0) * 50 / 111_320,
                                                 longitude: -81.8 + east / (111_320 * cos(28.6 * .pi / 180))) }
    }

    func testJoinBesideAKeptStretchGivesWay() {
        // Stretch one matched 20 m over, stretch two kept as Apple's: joining them would cross
        // the median, so stretch one is kept as Apple's too.
        let apple = north(400)
        let samples = RouteRoadMatcher.samples(of: apple)
        let chunks = RouteRoadMatcher.chunks(of: samples)
        let shifted = north(400, east: 20)
        let first = chunks[0]
        let pieces: [[CLLocationCoordinate2D]?] = [Array(shifted[first.first!...first.last!])] + Array(repeating: nil, count: chunks.count - 1)
        let out = RouteRoadMatcher.assemble(original: apple, samples: samples, chunks: chunks, pieces: pieces)
        XCTAssertTrue(out.allSatisfy { RouteRoadMatcher.distance(from: $0, to: apple) < 0.5 })
        // Both matched, both 20 m over: joined, every point on the shifted line.
        let both: [[CLLocationCoordinate2D]?] = chunks.map { Array(shifted[$0.first!...$0.last!]) }
        let joined = RouteRoadMatcher.assemble(original: apple, samples: samples, chunks: chunks, pieces: both)
        XCTAssertTrue(joined.allSatisfy { RouteRoadMatcher.distance(from: $0, to: shifted) < 0.5 })
    }

    func testSquareLoopIsRefused() {
        let apple = north(60)
        let k = 111_320 * cos(28.6 * .pi / 180)
        let c = apple[30]
        func at(_ dn: Double, _ de: Double) -> CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: c.latitude + dn / 111_320, longitude: c.longitude + de / k)
        }
        // Round a 20 m square off the road and back onto it.
        let loop = Array(apple.prefix(31)) + [at(0, 20), at(20, 20), at(20, 0), at(0, 0)] + Array(apple.suffix(29))
        XCTAssertFalse(RouteRoadMatcher.accepts(loop, against: apple))
    }

    func testStopPassedTwiceKeepsItsVisit() throws {
        // Out to a turnaround and back the same way, with a stop on the way back.
        let out = north(10)
        let back = Array(out.reversed().dropFirst())
        var route = RouteOption(coordinates: out + back, travelTime: 60, distanceMeters: 900, summary: "", transitSteps: [])
        route.stopIndices = [14]   // on the way back, at the same spot as index 4
        let moved = try XCTUnwrap(route.replacingCoordinates(with: out + back))
        XCTAssertEqual(moved.stopIndices, [14])
    }
}

extension RouteRoadMatcherTests {
    /// Out and back along a divided road, Apple's outbound line on the far carriageway (as on the
    /// Turnpike): the outbound turn must stay on the outbound leg, not jump to the return leg
    /// that runs right over Apple's point.
    func testOutboundTurnStaysOnTheWayOut() throws {
        let k = 111_320 * cos(28.6 * .pi / 180)
        func pt(_ n: Double, _ e: Double) -> CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: 28.6 + n / 111_320, longitude: -81.8 + e / k)
        }
        // Apple: out along e = 0 (really the return carriageway), back along e = 0.
        let appleOut = (0...20).map { pt(Double($0) * 50, 0) }
        let apple = appleOut + appleOut.reversed().dropFirst()
        // Matched: out along e = 20 (the correct side), back along e = 0.
        let matchedOut = (0...20).map { pt(Double($0) * 50, 20) }
        let matched = matchedOut + appleOut.reversed().dropFirst()
        var route = RouteOption(coordinates: apple, travelTime: 60, distanceMeters: 2000, summary: "", transitSteps: [])
        // Step one: 300 m out to the end (1000 m) and back to 300 m, 1400 m. Step two from there.
        route.steps = [RouteStep(instruction: "Keep right", distanceMeters: 1400), RouteStep(instruction: "Turn", distanceMeters: 300)]
        route.steps[0].startCoordinate = pt(300, 0)     // outbound, 300 m out
        route.steps[1].startCoordinate = pt(300, 0)     // the same spot on the way back
        let moved = try XCTUnwrap(route.replacingCoordinates(with: matched))
        let first = try XCTUnwrap(moved.steps[0].startCoordinate)
        let second = try XCTUnwrap(moved.steps[1].startCoordinate)
        XCTAssertEqual(RouteRoadMatcher.distance(first, pt(300, 20)), 0, accuracy: 1, "outbound turn on the outbound leg")
        XCTAssertEqual(RouteRoadMatcher.distance(second, pt(300, 0)), 0, accuracy: 1, "return turn on the return leg")
    }
}

extension RouteRoadMatcherTests {
    private func p(_ n: Double, _ e: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: 28.6 + n / 111_320, longitude: -81.8 + e / (111_320 * cos(28.6 * .pi / 180)))
    }

    /// GPT 6.1 Sol's round 18 case: a fork over a 200 m boundary, 180 degrees of extra turning.
    func testForkAcrossAWindowBoundaryIsRefused() {
        let apple = stride(from: 0.0, through: 400, by: 10).map { p($0, 0) }
        let fork = stride(from: 0.0, through: 170, by: 10).map { p($0, 0) } + [p(175, 0), p(200, 25), p(225, 0)]
            + stride(from: 230.0, through: 400, by: 10).map { p($0, 0) }
        XCTAssertFalse(RouteRoadMatcher.accepts(fork, against: apple))
    }

    /// Out and back along exactly the same road: the step on the way back keeps its own vertex.
    func testSameRoadOutAndBackStepsKeepTheirVisits() throws {
        let out = stride(from: 0.0, through: 1000, by: 100).map { p($0, 0) }
        let line = out + out.reversed().dropFirst()
        var route = RouteOption(coordinates: line, travelTime: 60, distanceMeters: 2000, summary: "", transitSteps: [])
        // Step one runs from 300 m out to the end and back to 300 m (1400 m); step two starts there.
        route.steps = [RouteStep(instruction: "Out", distanceMeters: 1400), RouteStep(instruction: "Back", distanceMeters: 300)]
        route.steps[0].startCoordinate = p(300, 0)
        route.steps[1].startCoordinate = p(300, 0)
        let moved = try XCTUnwrap(route.replacingCoordinates(with: line))
        let indices = try XCTUnwrap(moved.stepVertexIndices)
        XCTAssertEqual(indices, [3, 17])
    }
}

extension RouteRoadMatcherTests {
    /// Arriving at a stop and setting off again: two steps at one spot share its vertex, and
    /// the match is not refused for it.
    func testArriveAndDepartShareTheStop() throws {
        let line = stride(from: 0.0, through: 1000, by: 100).map { p($0, 0) }
        var route = RouteOption(coordinates: line, travelTime: 60, distanceMeters: 1000, summary: "", transitSteps: [])
        route.steps = [RouteStep(instruction: "Head north", distanceMeters: 500),
                       RouteStep(instruction: "Arrive at stop", distanceMeters: 0),
                       RouteStep(instruction: "Continue north", distanceMeters: 500)]
        route.steps[0].startCoordinate = p(0, 0)
        route.steps[1].startCoordinate = p(500, 0)
        route.steps[2].startCoordinate = p(500, 0)
        route.stopIndices = [5]
        let moved = try XCTUnwrap(route.replacingCoordinates(with: line.map { p(($0.latitude - 28.6) * 111_320, 15) }))
        XCTAssertEqual(moved.stepVertexIndices, [0, 5, 5])
        XCTAssertEqual(moved.stopIndices, [5])
    }
}

extension RouteRoadMatcherTests {
    /// GPT 6.1 Sol's round 19 case: 100 m to a turnaround and back, Apple drawing both ways on
    /// one line, Mapbox's way out 20 m over. The turn at 50 m out stays on the way out.
    func testShortTurnaroundKeepsTheWayOut() throws {
        let out = stride(from: 0.0, through: 100, by: 10).map { p($0, 0) }
        let apple = out + out.reversed().dropFirst()
        let matched = stride(from: 0.0, through: 100, by: 10).map { p($0, 20) } + out.reversed().dropFirst()
        var route = RouteOption(coordinates: apple, travelTime: 60, distanceMeters: 200, summary: "", transitSteps: [])
        route.steps = [RouteStep(instruction: "Start", distanceMeters: 50), RouteStep(instruction: "Keep", distanceMeters: 100),
                       RouteStep(instruction: "Back", distanceMeters: 50)]
        route.steps[0].startCoordinate = p(0, 0)
        route.steps[1].startCoordinate = p(50, 0)    // 50 m out
        route.steps[2].startCoordinate = p(50, 0)    // the same spot, 150 m along, on the way back
        let moved = try XCTUnwrap(route.replacingCoordinates(with: matched))
        XCTAssertEqual(RouteRoadMatcher.distance(moved.steps[1].startCoordinate!, p(50, 20)), 0, accuracy: 1)
        XCTAssertEqual(RouteRoadMatcher.distance(moved.steps[2].startCoordinate!, p(50, 0)), 0, accuracy: 1)
    }
}

extension RouteRoadMatcherTests {
    /// Fable 5.2's round 19 case: one pass, dense vertices near the turn, the new line 40 m
    /// longer by then. The turn stays where it is, not on a vertex nearer the expected distance.
    func testDriftDoesNotMoveAnOrdinaryTurn() throws {
        let apple = stride(from: 0.0, through: 2000, by: 100).map { p($0, 0) }
        // The matched line wanders 40 m extra early on, then dense vertices round 1000 m.
        var matched = [p(0, 0), p(200, 30), p(400, 0)]
        matched += stride(from: 500.0, through: 2000, by: 15).map { p($0, 0) }
        var route = RouteOption(coordinates: apple, travelTime: 60, distanceMeters: 2000, summary: "", transitSteps: [])
        route.steps = [RouteStep(instruction: "Start", distanceMeters: 1000), RouteStep(instruction: "Turn", distanceMeters: 1000)]
        route.steps[0].startCoordinate = p(0, 0)
        route.steps[1].startCoordinate = p(1000, 0)
        let moved = try XCTUnwrap(route.replacingCoordinates(with: matched))
        XCTAssertEqual(RouteRoadMatcher.distance(moved.steps[1].startCoordinate!, p(1000, 0)), 0, accuracy: 2)
    }
}

extension RouteRoadMatcherTests {
    /// The reviewers' round 20 case: three stretches need the same 20 m correction, the third
    /// times out. All three fall back together, and all three are left waiting, so a retry
    /// can bring them back as one.
    func testNeighboursGivenUpForATimeoutWaitToo() {
        let apple = (0..<600).map { p(Double($0) * 50, 0) }
        let shifted = (0..<600).map { p(Double($0) * 50, 20) }
        let samples = RouteRoadMatcher.samples(of: apple)
        let chunks = RouteRoadMatcher.chunks(of: samples)
        XCTAssertGreaterThanOrEqual(chunks.count, 3)
        var pieces: [[CLLocationCoordinate2D]?] = chunks.map { Array(shifted[$0.first!...$0.last!]) }
        pieces[2] = nil
        let assembly = RouteRoadMatcher.assembleDetailed(original: apple, chunks: chunks, pieces: pieces)
        XCTAssertEqual(assembly.passed.prefix(3), [true, true, false])
        XCTAssertEqual(assembly.used.prefix(3), [false, false, false])
        XCTAssertTrue(assembly.line.allSatisfy { RouteRoadMatcher.distance(from: $0, to: apple) < 0.5 })
    }
}

extension RouteRoadMatcherTests {
    /// End to end, with a stand-in for Mapbox that puts every stretch 20 m over (the right
    /// carriageway). The first try loses one stretch in the middle to a timeout, and its
    /// neighbours fall back with it; the retry brings the whole line over.
    func testTimedOutStretchAndItsNeighboursRecoverOnRetry() async {
        let apple = stride(from: 0.0, through: 45_000, by: 500).map { p($0, 0) }
        let route = RouteOption(coordinates: apple, travelTime: 1800, distanceMeters: 45_000, summary: "", transitSteps: [])
        let k = 111_320 * cos(28.6 * .pi / 180)
        @Sendable func over(_ points: [CLLocationCoordinate2D]) -> RouteRoadMatcher.Outcome {
            .matched(points.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude + 20 / k) })
        }
        // The stretch starting between 15 and 30 km gets no answer the first time.
        let first = await RouteRoadMatcher.matched(route, budget: 10) { points in
            let start = (points[0].latitude - 28.6) * 111_320
            return start > 15_000 && start < 30_000 ? .failed : over(points)
        }
        XCTAssertTrue(first.roadMatchPending)
        let second = await RouteRoadMatcher.matched(first, budget: 10) { over($0) }
        XCTAssertFalse(second.roadMatchPending)
        let target = stride(from: 0.0, through: 45_000, by: 500).map { p($0, 20) }
        let interior = second.coordinates.dropFirst().dropLast()
        XCTAssertTrue(interior.allSatisfy { RouteRoadMatcher.distance(from: $0, to: target) < 1 },
                      "every point on the right carriageway after the retry")
    }
}

extension RouteRoadMatcherTests {
    /// GPT 6.1 Sol's and Astra's round 21 case: the car is already in the third stretch of a
    /// waiting run when the retry comes. The whole run, behind the car too, is asked for, and
    /// the correction ahead survives.
    func testRetryWithTheCarInsideTheWaitingRun() async {
        let apple = stride(from: 0.0, through: 45_000, by: 500).map { p($0, 0) }
        let route = RouteOption(coordinates: apple, travelTime: 1800, distanceMeters: 45_000, summary: "", transitSteps: [])
        let k = 111_320 * cos(28.6 * .pi / 180)
        @Sendable func over(_ points: [CLLocationCoordinate2D]) -> RouteRoadMatcher.Outcome {
            .matched(points.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude + 20 / k) })
        }
        let first = await RouteRoadMatcher.matched(route, budget: 10) { points in
            let start = (points[0].latitude - 28.6) * 111_320
            return start > 15_000 && start < 30_000 ? .failed : over(points)
        }
        XCTAssertTrue(first.roadMatchPending)
        // The car 35 km along, past the first two stretches of the waiting run.
        let carIndex = first.coordinates.firstIndex { ($0.latitude - 28.6) * 111_320 >= 35_000 } ?? 0
        let second = await RouteRoadMatcher.matched(first, budget: 10, skippingBefore: carIndex) { over($0) }
        XCTAssertFalse(second.roadMatchPending)
        let target = stride(from: 0.0, through: 45_000, by: 500).map { p($0, 20) }
        let ahead = second.coordinates.filter { ($0.latitude - 28.6) * 111_320 > 35_000 }.dropLast()
        XCTAssertFalse(ahead.isEmpty)
        XCTAssertTrue(ahead.allSatisfy { RouteRoadMatcher.distance(from: $0, to: target) < 1 }, "the road ahead corrected")
    }
}
