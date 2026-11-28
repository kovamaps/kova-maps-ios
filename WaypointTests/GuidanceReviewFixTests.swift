import CoreLocation
import XCTest
@testable import Waypoint

/// Answers every request with an immediate failure, so services under test never reach the
/// network.
final class OfflineURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}

    static var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineURLProtocol.self]
        return URLSession(configuration: configuration)
    }
}

// MARK: - Lanes

/// The lane row only from the route's own junction, and the right lanes lit.
final class LaneVerificationTests: XCTestCase {
    private let origin = CLLocationCoordinate2D(latitude: 28.44, longitude: -81.31)

    private func at(_ east: Double, _ north: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: origin.latitude + north / 111_320,
                               longitude: origin.longitude + east / (111_320 * cos(origin.latitude * .pi / 180)))
    }

    /// North for 300 m to the junction at (0, 300), then right (east) for 300 m.
    private var rightTurn: (route: [CLLocationCoordinate2D], pivot: Int, junction: CLLocationCoordinate2D) {
        let approach = (0...15).map { at(0, Double($0) * 20) }
        let exit = (1...15).map { at(Double($0) * 20, 300) }
        return (approach + exit, 15, at(0, 300))
    }

    private func response(_ intersections: [String]) -> Data {
        Data("""
        {"code":"Ok","matchings":[{"legs":[{"steps":[{"intersections":[\(intersections.joined(separator: ","))]}]}]}]}
        """.utf8)
    }

    private func node(_ c: CLLocationCoordinate2D, bearings: [Int], into: Int, out: Int, lanes: String? = nil, entry: [Bool]? = nil) -> String {
        let lanesField = lanes.map { #","lanes":"# + $0 } ?? ""
        let entryField = entry.map { #","entry":["# + $0.map { $0 ? "true" : "false" }.joined(separator: ",") + "]" } ?? ""
        return #"{"location":[\#(c.longitude),\#(c.latitude)],"bearings":\#(bearings),"in":\#(into),"out":\#(out)\#(lanesField)\#(entryField)}"#
    }

    private let rightLanes = #"[{"valid":false,"indications":["straight"]},{"valid":true,"indications":["right"]}]"#

    func testNodeWhoseWaysMatchTheRouteGivesItsLanes() throws {
        let turn = rightTurn
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(turn.route, pivot: turn.pivot, around: turn.junction))
        let data = response([node(turn.junction, bearings: [0, 90, 180, 270], into: 2, out: 1, lanes: rightLanes)])
        XCTAssertEqual(try LaneGuidanceService.mapboxRaw(from: data, at: turn.junction, trace: trace), "mapbox:straight|right*")
    }

    /// The same place, but Mapbox's way out is west: another arm, not this turn. Not matched,
    /// which is remembered for a week, never stored as "no lanes".
    func testNodeWhoseWayOutIsNotTheRoutesIsNotMatched() throws {
        let turn = rightTurn
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(turn.route, pivot: turn.pivot, around: turn.junction))
        let data = response([node(turn.junction, bearings: [0, 90, 180, 270], into: 2, out: 3, lanes: rightLanes)])
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: turn.junction, trace: trace)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .notMatched)
        }
    }

    /// A divided road: the left turn is made at the second carriageway (westbound), and the
    /// lanes sit on the entry node 25 m back at the first (eastbound). Each carriageway is
    /// one-way, opposite ways: the same crossing, so the row is borrowed.
    func testEntryNodeOfTheSameDividedJunctionLendsItsRow() throws {
        let approach = (0...15).map { at(0, Double($0) * 20) }
        let exit = (1...15).map { at(-Double($0) * 20, 300) }
        let junction = at(0, 300)
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(approach + exit, pivot: 15, around: junction))
        let leftLanes = #"[{"valid":true,"indications":["left"]},{"valid":false,"indications":["straight"]}]"#
        let data = response([
            node(at(0, 280), bearings: [0, 90, 180, 270], into: 2, out: 0, lanes: leftLanes, entry: [true, true, false, false]),
            node(junction, bearings: [0, 90, 180, 270], into: 2, out: 3, entry: [false, false, false, true]),
        ])
        XCTAssertEqual(try LaneGuidanceService.mapboxRaw(from: data, at: junction, trace: trace), "mapbox:left*|straight")
    }

    /// Two ordinary two-way streets 25 m apart (both directions enterable): separate junctions,
    /// whatever their bearings; the first street's row is not the second's.
    func testTwoNearbyTwoWayStreetsDoNotShareARow() throws {
        let turn = rightTurn
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(turn.route, pivot: turn.pivot, around: turn.junction))
        let throughRight = #"[{"valid":false,"indications":["straight"]},{"valid":true,"active":true,"indications":["straight","right"]}]"#
        let data = response([
            node(at(0, 275), bearings: [0, 90, 180, 270], into: 2, out: 0, lanes: throughRight, entry: [true, true, false, true]),
            node(turn.junction, bearings: [0, 90, 180, 270], into: 2, out: 1, entry: [true, true, false, true]),
        ])
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: turn.junction, trace: trace))
    }

    /// A separate junction 25 m back (its cross road is not parallel to the turn's): its row is
    /// for going through it, not this turn. Not borrowed, and not stored as "no lanes".
    func testSeparateJunctionBehindDoesNotLendItsRow() throws {
        let turn = rightTurn
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(turn.route, pivot: turn.pivot, around: turn.junction))
        let data = response([
            node(at(0, 275), bearings: [0, 45, 180], into: 2, out: 0, lanes: rightLanes),
            node(turn.junction, bearings: [0, 90, 180, 270], into: 2, out: 1),
        ])
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: turn.junction, trace: trace)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .inconclusive)
        }
    }

    /// Checked against the route, a node that does not show its ways in and out is not used.
    func testUnverifiableNodeIsNotMatched() throws {
        let turn = rightTurn
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(turn.route, pivot: turn.pivot, around: turn.junction))
        let bare = #"{"location":[\#(turn.junction.longitude),\#(turn.junction.latitude)],"lanes":\#(rightLanes)}"#
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: response([bare]), at: turn.junction, trace: trace)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .notMatched)
        }
    }

    /// A separate street crossing between the entry node and the turn: two junctions, so the
    /// entry node's row is not this turn's.
    func testNoBorrowingAcrossAStreetInBetween() throws {
        let turn = rightTurn
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(turn.route, pivot: turn.pivot, around: turn.junction))
        let data = response([
            node(at(0, 265), bearings: [0, 90, 180, 270], into: 2, out: 0, lanes: rightLanes),
            node(at(0, 282), bearings: [0, 45, 180, 225], into: 2, out: 0),
            node(turn.junction, bearings: [0, 90, 180, 270], into: 2, out: 1),
        ])
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: turn.junction, trace: trace))
    }

    /// A one-way street, then a two-way one 25 m on where the route turns: two junctions.
    /// The first street's row is not the second's, though the first is one-way.
    func testOneWayThenTwoWayDoNotShareARow() throws {
        let approach = (0...15).map { at(0, Double($0) * 20) }
        let exit = (1...15).map { at(-Double($0) * 20, 300) }
        let junction = at(0, 300)
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(approach + exit, pivot: 15, around: junction))
        let lanes = #"[{"valid":true,"active":true,"indications":["straight","left"]},{"valid":true,"indications":["straight"]}]"#
        let data = response([
            node(at(0, 275), bearings: [0, 90, 180, 270], into: 2, out: 0, lanes: lanes, entry: [true, true, false, false]),
            node(junction, bearings: [0, 90, 180, 270], into: 2, out: 3, entry: [true, true, false, true]),
        ])
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: junction, trace: trace))
    }

    /// A shallow fork: Mapbox matched the trace onto the other arm (its points snapped well
    /// away from where they were sent past the junction). Not this arm's lanes.
    func testSiblingArmMatchIsNotMatched() throws {
        let turn = rightTurn
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(turn.route, pivot: turn.pivot, around: turn.junction))
        let snapped = trace.path.enumerated().map { index, point -> String in
            // Past the junction the snapped points sit 25 m north of those sent.
            let shift = index > trace.path.count / 2 + 1 ? 25.0 / 111_320 : 0
            return #"{"location":[\#(point.longitude),\#(point.latitude + shift)]}"#
        }.joined(separator: ",")
        let data = Data(#"{"code":"Ok","tracepoints":[\#(snapped)],"matchings":[{"legs":[{"steps":[{"intersections":[\#(node(turn.junction, bearings: [0, 90, 180, 270], into: 2, out: 1, lanes: rightLanes))]}]}]}]}"#.utf8)
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: turn.junction, trace: trace)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .armMismatch, "remembered for a day, not a week")
        }
    }

    /// A normal four-leg divided crossing: at the far carriageway straight on is open too. The
    /// entry node's row is still this turn's.
    func testFourLegDividedCrossingLendsItsRow() throws {
        let approach = (0...15).map { at(0, Double($0) * 20) }
        let exit = (1...15).map { at(-Double($0) * 20, 300) }
        let junction = at(0, 300)
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(approach + exit, pivot: 15, around: junction))
        let leftLanes = #"[{"valid":true,"indications":["left"]},{"valid":false,"indications":["straight"]}]"#
        let data = response([
            node(at(0, 280), bearings: [0, 90, 180, 270], into: 2, out: 0, lanes: leftLanes, entry: [true, true, false, false]),
            node(junction, bearings: [0, 90, 180, 270], into: 2, out: 3, entry: [true, false, false, true]),
        ])
        XCTAssertEqual(try LaneGuidanceService.mapboxRaw(from: data, at: junction, trace: trace), "mapbox:left*|straight")
    }

    /// Tracepoints dropped where the arms part prove nothing: inconclusive, not this arm's row.
    func testDroppedTracepointsPastTheJunctionAreInconclusive() throws {
        let turn = rightTurn
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(turn.route, pivot: turn.pivot, around: turn.junction))
        let snapped = trace.path.enumerated().map { index, point -> String in
            index > trace.path.count / 2 ? "null" : #"{"location":[\#(point.longitude),\#(point.latitude)]}"#
        }.joined(separator: ",")
        let data = Data(#"{"code":"Ok","tracepoints":[\#(snapped)],"matchings":[{"legs":[{"steps":[{"intersections":[\#(node(turn.junction, bearings: [0, 90, 180, 270], into: 2, out: 1, lanes: rightLanes))]}]}]}]}"#.utf8)
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: turn.junction, trace: trace)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .inconclusive)
        }
    }

    /// A tagged way ending 20 m before the turn (at a side street) is that junction's paint,
    /// not this one's.
    @MainActor func testWayEndingShortOfTheJunctionIsNotTheApproach() {
        let approach = way(["turn:lanes": "left|through", "oneway": "yes"], [at(0, 100), at(0, 280)])
        XCTAssertNil(LaneGuidanceService.approachLanes(in: [approach], at: at(0, 300), travelling: 0, approach: approachIn))
    }

    /// A long straight segment past the turn still gives the arm check probes to match.
    func testTraceProbesALongStraightExit() throws {
        let approach = (0...15).map { at(0, Double($0) * 20) }
        let exit = [at(600, 300)]   // one 600 m segment after the turn
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(approach + exit, pivot: 15, around: at(0, 300)))
        let past = trace.path.filter { $0.longitude > at(20, 300).longitude }
        XCTAssertGreaterThanOrEqual(past.count, 3)
    }

    /// Approach shifted 13 m one way, the arm after the junction 15 m the other: the other arm.
    func testSignedTracepointShiftAcrossTheJunctionIsInconclusive() throws {
        let turn = rightTurn
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(turn.route, pivot: turn.pivot, around: turn.junction))
        let pivot = turn.route[turn.pivot]
        let snapped = trace.path.map { point -> String in
            // Before the turn (heading north) shifted 13 m east; after it (heading east) shifted 15 m north.
            if point.latitude < pivot.latitude - 0.0001 {
                return #"{"location":[\#(point.longitude + 13.0 / (111_320 * cos(point.latitude * .pi / 180))),\#(point.latitude)]}"#
            }
            return #"{"location":[\#(point.longitude),\#(point.latitude + 15.0 / 111_320)]}"#
        }.joined(separator: ",")
        let data = Data(#"{"code":"Ok","tracepoints":[\#(snapped)],"matchings":[{"legs":[{"steps":[{"intersections":[\#(node(turn.junction, bearings: [0, 90, 180, 270], into: 2, out: 1, lanes: rightLanes))]}]}]}]}"#.utf8)
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: turn.junction, trace: trace))
    }

    /// The route's line sitting 13 m from Mapbox's road all the way along a wide avenue (before
    /// and after the junction alike) is not the other arm.
    func testUniformTracepointOffsetIsNotAForkMismatch() throws {
        let turn = rightTurn
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(turn.route, pivot: turn.pivot, around: turn.junction))
        let snapped = trace.path.map { point in
            #"{"location":[\#(point.longitude),\#(point.latitude + 13.0 / 111_320)]}"#
        }.joined(separator: ",")
        let data = Data(#"{"code":"Ok","tracepoints":[\#(snapped)],"matchings":[{"legs":[{"steps":[{"intersections":[\#(node(turn.junction, bearings: [0, 90, 180, 270], into: 2, out: 1, lanes: rightLanes))]}]}]}]}"#.utf8)
        XCTAssertEqual(try LaneGuidanceService.mapboxRaw(from: data, at: turn.junction, trace: trace), "mapbox:straight|right*")
    }

    /// A 3-degree split: the arms are within the match radius of each other up to 170 m on,
    /// and only the trace's later points show Mapbox followed the sibling arm. Not its lanes.
    func testShallowForkDivergingLateIsAnArmMismatch() throws {
        let approach = (0...15).map { at(0, Double($0) * 20) }
        let angle = 3.0 * .pi / 180
        let exit = (1...15).map { at(Double($0) * 20 * sin(angle), 300 + Double($0) * 20 * cos(angle)) }
        let junction = at(0, 300)
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(approach + exit, pivot: 15, around: junction))
        let slightLanes = #"[{"valid":false,"indications":["straight"]},{"valid":true,"indications":["slight right"]}]"#
        func body(lateShift: Double, from: Double = 175) -> Data {
            let snapped = trace.path.map { point -> String in
                let north = (point.latitude - junction.latitude) * 111_320
                let shift = north > from ? lateShift / (111_320 * cos(point.latitude * .pi / 180)) : 0
                return #"{"location":[\#(point.longitude - shift),\#(point.latitude)]}"#
            }.joined(separator: ",")
            return Data(#"{"code":"Ok","tracepoints":[\#(snapped)],"matchings":[{"legs":[{"steps":[{"intersections":[\#(node(junction, bearings: [3, 180, 355], into: 1, out: 0, lanes: slightLanes))]}]}]}]}"#.utf8)
        }
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: body(lateShift: 14), at: junction, trace: trace)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .armMismatch)
        }
        XCTAssertNoThrow(try LaneGuidanceService.mapboxRaw(from: body(lateShift: 0), at: junction, trace: trace), "on its own arm all along")
        // Off the arm from 140 m: one run across the 170 m cutoff, not two short ones.
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: body(lateShift: 14, from: 140), at: junction, trace: trace)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .armMismatch)
        }
    }

    /// A gentle maneuver whose own node is missing from Mapbox's list: a signal 15 m on along
    /// the same road passes every bearing check, but is not this junction. Inconclusive.
    func testGentleManeuverNodeDisplacedAlongTheRoadIsNotTaken() throws {
        let approach = (0...15).map { at(0, Double($0) * 20) }
        let angle = 3.0 * .pi / 180
        let exit = (1...15).map { at(Double($0) * 20 * sin(angle), 300 + Double($0) * 20 * cos(angle)) }
        let junction = at(0, 300)
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(approach + exit, pivot: 15, around: junction))
        let lanes = #"[{"valid":false,"indications":["straight"]},{"valid":true,"indications":["slight right"]}]"#
        let displaced = at(15 * sin(angle), 300 + 15 * cos(angle))
        let data = response([node(displaced, bearings: [3, 183, 270], into: 1, out: 0, lanes: lanes)])
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: junction, trace: trace)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .displaced)
        }
        // A split node (two shallow ways out) 15 m on: the fork's own gore, placed differently
        // by the two maps. Taken.
        let split = response([node(displaced, bearings: [3, 183, 350], into: 1, out: 0, lanes: lanes)])
        XCTAssertNoThrow(try LaneGuidanceService.mapboxRaw(from: split, at: junction, trace: trace))
        // Two shallow legs, but the second is a one-way feeder coming in: no split. Refused.
        let feeder = response([node(displaced, bearings: [3, 183, 350], into: 1, out: 0, lanes: lanes, entry: [true, false, false])])
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: feeder, at: junction, trace: trace)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .displaced)
        }
        let atJunction = response([node(junction, bearings: [3, 180, 270], into: 1, out: 0, lanes: lanes)])
        XCTAssertNoThrow(try LaneGuidanceService.mapboxRaw(from: atJunction, at: junction, trace: trace))
    }

    /// One-way streets 25 m apart in opposite directions look like a divided road; a row whose
    /// lit lane is shared with going straight is the earlier street's own, not borrowed.
    func testSharedThroughLeftRowIsNotBorrowed() throws {
        let approach = (0...15).map { at(0, Double($0) * 20) }
        let exit = (1...15).map { at(-Double($0) * 20, 300) }
        let junction = at(0, 300)
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(approach + exit, pivot: 15, around: junction))
        let shared = #"[{"valid":true,"active":true,"indications":["straight","left"]},{"valid":true,"indications":["straight"]}]"#
        let data = response([
            node(at(0, 280), bearings: [0, 90, 180, 270], into: 2, out: 0, lanes: shared, entry: [true, true, false, false]),
            node(junction, bearings: [0, 90, 180, 270], into: 2, out: 3, entry: [false, false, false, true]),
        ])
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: junction, trace: trace))
    }

    /// A junction at the start of a 3 km straight: the trace stays within Mapbox's limit.
    func testTraceStaysWithinMapboxLimit() throws {
        let approach = (0...15).map { at(0, Double($0) * 20) }
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(approach + [at(3_000, 300)], pivot: 15, around: at(0, 300)))
        XCTAssertLessThanOrEqual(trace.path.count, 90)
        XCTAssertLessThan(trace.path.last.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude)
            .distance(from: CLLocation(latitude: 40.0, longitude: 0)) } ?? 0, .infinity)
        let lastEast = (trace.path.last!.longitude - at(0, 300).longitude) * 111_320 * cos(28.44 * .pi / 180)
        XCTAssertLessThan(lastEast, 320, "clipped to 300 m past the junction")
    }

    /// A gentle turn MapKit named from geometry does not override Mapbox's active lanes.
    @MainActor func testSlightTurnKeepsMapboxActiveLanes() {
        let raw = LaneGuidanceService.mapboxPrefix + "straight|straight*|straight;merge right"
        XCTAssertFalse(LaneGuidanceService.parse(raw, for: "TURN_SLIGHT_RIGHT").isEmpty)
    }

    /// A row with a blank or unknown lit lane is not drawn or stored.
    func testUnrenderableMapboxRowsAreRejected() {
        XCTAssertTrue(LaneGuidanceService.isRenderable("mapbox:straight|straight*|right"))
        XCTAssertTrue(LaneGuidanceService.isRenderable("mapbox:straight|none*|right"), "Mapbox's own none is an unmarked lane")
        XCTAssertFalse(LaneGuidanceService.isRenderable("mapbox:straight|straight|right"), "nothing lit")
        XCTAssertFalse(LaneGuidanceService.isRenderable("mapbox:straight|*|right"), "an empty indication")
        XCTAssertFalse(LaneGuidanceService.isRenderable("mapbox:straight|hovercraft*|right"), "an unknown one")
    }

    /// An unmarked lane lit for a named turn counts on the turn's side of the painted lanes.
    @MainActor func testUnmarkedLitLaneOnTheTurnSideServesTheTurn() {
        XCTAssertEqual(LaneGuidanceService.parse("mapbox:none*|straight|straight", for: "TURN_LEFT").map(\.isRecommended),
                       [true, false, false])
        XCTAssertTrue(LaneGuidanceService.parse("mapbox:straight|none*|right", for: "TURN_LEFT").isEmpty,
                      "a through lane on its left: not the left-turn lane")
    }

    /// OSM's slight turns light slight-turn lanes, or the through lanes when none is painted;
    /// never a plain left arrow.
    @MainActor func testSlightTurnNeverLightsAPlainTurnLane() {
        XCTAssertEqual(LaneGuidanceService.parse("left|slight_left;through|through", for: "TURN_SLIGHT_LEFT").map(\.isRecommended),
                       [false, true, false])
        // None painted: no strip, whatever the bend (a gentle split is as likely a fork).
        XCTAssertTrue(LaneGuidanceService.parse("left;through|through|through", for: "TURN_SLIGHT_LEFT", bend: -5).isEmpty)
        XCTAssertTrue(LaneGuidanceService.parse("through|through|through|through", for: "TURN_SLIGHT_RIGHT", bend: 4).isEmpty)
        XCTAssertTrue(LaneGuidanceService.parse("through|through|through;right", for: "TURN_SLIGHT_RIGHT", bend: 3).isEmpty)
        XCTAssertTrue(LaneGuidanceService.parse("left|through|through|right", for: "TURN_SLIGHT_RIGHT", bend: 32).isEmpty)
        XCTAssertTrue(LaneGuidanceService.parse("left|through|through|right", for: "TURN_SLIGHT_RIGHT").isEmpty)
        // A plain left still serves a left.
        XCTAssertEqual(LaneGuidanceService.parse("left|through", for: "TURN_LEFT").map(\.isRecommended), [true, false])
    }

    /// A named turn still has its lit lanes checked against its side; a ramp or fork trusts
    /// the verified arm's active lanes.
    @MainActor func testSideFilterOnlyForNamedTurns() {
        let raw = LaneGuidanceService.mapboxPrefix + "left*|straight|right"
        XCTAssertTrue(LaneGuidanceService.parse(raw, for: "TURN_RIGHT").isEmpty)
        XCTAssertFalse(LaneGuidanceService.parse(raw, for: "FORK_RIGHT").isEmpty)
    }

    // MARK: OSM ways

    private func way(_ tags: [String: String], _ points: [CLLocationCoordinate2D]) -> LaneGuidanceService.OverpassResponse.Element {
        let tagJSON = tags.map { "\"\($0.key)\":\"\($0.value)\"" }.joined(separator: ",")
        let geometry = points.map { "{\"lat\":\($0.latitude),\"lon\":\($0.longitude)}" }.joined(separator: ",")
        return try! JSONDecoder().decode(LaneGuidanceService.OverpassResponse.Element.self,
                                         from: Data("{\"tags\":{\(tagJSON)},\"geometry\":[\(geometry)]}".utf8))
    }

    private var approachIn: [CLLocationCoordinate2D] { [at(0, 260), at(0, 280), at(0, 300)] }

    /// A left across a divided road: the short link across the median carries its own
    /// arrows for the second half of the turn; the approach's are the ones that matter.
    @MainActor func testMedianConnectorIsNotTheApproach() {
        let approach = way(["turn:lanes": "left|through", "oneway": "yes"], [at(0, 100), at(0, 300)])
        let median = way(["turn:lanes": "left", "oneway": "yes"], [at(0, 285), at(0, 300)])
        XCTAssertEqual(LaneGuidanceService.approachLanes(in: [median, approach], at: at(0, 300), travelling: 0,
                                                         approach: approachIn), "left|through")
    }

    /// `oneway=-1`: drawn against the traffic, driven against its drawing.
    @MainActor func testReversedOneWayIsReadInItsDirectionOfTraffic() {
        let drawnSouth = way(["turn:lanes": "left|through", "oneway": "-1"], [at(0, 300), at(0, 100)])
        XCTAssertEqual(LaneGuidanceService.approachLanes(in: [drawnSouth], at: at(0, 300), travelling: 0, approach: approachIn),
                       "left|through")
        // Driven the way it is drawn: against the traffic it carries.
        let drawnNorth = way(["turn:lanes": "left|through", "oneway": "-1"], [at(0, 100), at(0, 300)])
        XCTAssertNil(LaneGuidanceService.approachLanes(in: [drawnNorth], at: at(0, 300), travelling: 0, approach: approachIn))
    }

    /// A two-way road driven against its drawing reads only `turn:lanes:backward`; plain
    /// `turn:lanes` there is not this direction's.
    @MainActor func testTwoWayDrivenBackwardsNeedsBackwardLanes() {
        let plain = way(["turn:lanes": "left|through"], [at(0, 300), at(0, 100)])
        XCTAssertNil(LaneGuidanceService.approachLanes(in: [plain], at: at(0, 300), travelling: 0, approach: approachIn))
        let tagged = way(["turn:lanes:backward": "through|right"], [at(0, 300), at(0, 100)])
        XCTAssertEqual(LaneGuidanceService.approachLanes(in: [tagged], at: at(0, 300), travelling: 0, approach: approachIn),
                       "through|right")
    }

    /// Two ways ending at the junction, painted differently, neither closer: no strip. And a
    /// way running alongside 30 m off (a service road) is not the approach.
    @MainActor func testAmbiguousTiesAndSideRoadsGiveNoStrip() {
        let a = way(["turn:lanes": "left|through", "oneway": "yes"], [at(-3, 100), at(-3, 298)])
        let b = way(["turn:lanes": "through|right", "oneway": "yes"], [at(3, 100), at(3, 298)])
        XCTAssertNil(LaneGuidanceService.approachLanes(in: [a, b], at: at(0, 300), travelling: 0, approach: approachIn))
        let side = way(["turn:lanes": "left|through", "oneway": "yes"], [at(30, 100), at(30, 260), at(4, 300)])
        XCTAssertNil(LaneGuidanceService.approachLanes(in: [side], at: at(0, 300), travelling: 0, approach: approachIn))
    }
}

// MARK: - Cameras

@MainActor
final class CameraReviewFixTests: XCTestCase {
    private final class MemoryStore: KeyValueStore {
        var storage: [String: Any] = [:]
        func data(forKey defaultName: String) -> Data? { storage[defaultName] as? Data }
        func set(_ value: Any?, forKey defaultName: String) { storage[defaultName] = value }
    }

    private func toll(_ id: Int64, _ latitude: Double, _ longitude: Double) -> SpeedCamera {
        SpeedCamera(id: SpeedCamera.stableID(osmNodeID: id), coordinate: .init(latitude: latitude, longitude: longitude),
                    headingDegrees: 0, beamAngle: 360, rangeMeters: SpeedCamera.CameraType.tollGantry.defaultRangeMeters,
                    type: .tollGantry)
    }

    /// One gantry straddling two areas: each area merged its own half under its own lowest id.
    /// Merged again across both, it is one camera, under the group's lowest id, whichever
    /// order the areas arrived in.
    func testGantrySplitAcrossTwoAreasIsOneCamera() {
        let west = [toll(5_037_335_662, 40.602423, -74.062665), toll(10_566_120_938, 40.6018819, -74.0636528)]
        let east = [toll(1_934_649_422, 40.6020839, -74.0635744), toll(5_621_353_068, 40.6021539, -74.0627483)]
        let perArea = [SpeedCameraService.mergingTollLanes(west), SpeedCameraService.mergingTollLanes(east)]
        XCTAssertEqual(perArea.map(\.count), [1, 1], "each area holds its own half")
        for areas in [perArea, perArea.reversed()] {
            let shown = SpeedCameraService.combined(reports: [], areas: areas, traffic: [], trafficAreas: [], tollsAndTraffic: true)
            XCTAssertEqual(shown.count, 1)
            XCTAssertEqual(shown.first?.id, SpeedCamera.stableID(osmNodeID: 1_934_649_422), "the lowest OSM id stands for the gantry")
        }
    }

    func testTowerSwitchHidesTollsAndTrafficCameras() {
        let traffic = SpeedCamera(id: UUID(), coordinate: .init(latitude: 40.70, longitude: -73.95), headingDegrees: 0, beamAngle: 360,
                                  rangeMeters: 0, type: .trafficCamera)
        let radar = SpeedCamera(id: UUID(), coordinate: .init(latitude: 40.70, longitude: -73.951), headingDegrees: 0, beamAngle: 60,
                                rangeMeters: 200, type: .fixedRadar)
        let area = SpeedCameraService.tileKey(for: traffic.coordinate)
        let on = SpeedCameraService.combined(reports: [], areas: [[toll(1, 40.70, -73.952), radar]], traffic: [traffic],
                                             trafficAreas: [area], tollsAndTraffic: true)
        XCTAssertEqual(Set(on.map(\.type)), [.tollGantry, .fixedRadar, .trafficCamera])
        let off = SpeedCameraService.combined(reports: [], areas: [[toll(1, 40.70, -73.952), radar]], traffic: [traffic],
                                              trafficAreas: [area], tollsAndTraffic: false)
        XCTAssertEqual(off.map(\.type), [.fixedRadar])
        // Markers: webcams on their own condition, not the enforcement-alert setting.
        XCTAssertEqual(MapScreen.cameraMarkers(on, alertsOn: false, tollsAndTraffic: true).map(\.type), [.trafficCamera])
        XCTAssertTrue(MapScreen.cameraMarkers(on, alertsOn: true, tollsAndTraffic: false).allSatisfy { $0.type == .fixedRadar })
    }

    /// Traffic webcams show around the areas asked about even when Overpass failed for them
    /// (no mapped area held at all).
    func testTrafficCamerasDoNotNeedOverpass() {
        let traffic = SpeedCamera(id: UUID(), coordinate: .init(latitude: 40.70, longitude: -73.95), headingDegrees: 0, beamAngle: 360,
                                  rangeMeters: 0, type: .trafficCamera)
        let shown = SpeedCameraService.combined(reports: [], areas: [], traffic: [traffic],
                                                trafficAreas: [SpeedCameraService.tileKey(for: traffic.coordinate)], tollsAndTraffic: true)
        XCTAssertEqual(shown.count, 1)
    }

    func testOverpassFallbackDropsMailRuAndIsBounded() {
        XCTAssertFalse(SpeedCameraService.overpassEndpoints.contains { $0.contains("mail.ru") })
        XCTAssertLessThanOrEqual(SpeedCameraService.overpassBudget, 20)
    }

    func testTowerSwitchDefaultsOn() throws {
        XCTAssertTrue(RemoteConfig.normal.allows(.tollTrafficCameras))
        let absent = try XCTUnwrap(RemoteConfig.parse(Data(#"[{"key":"features","value":{}}]"#.utf8)))
        XCTAssertTrue(absent.allows(.tollTrafficCameras))
        let off = try XCTUnwrap(RemoteConfig.parse(Data(#"[{"key":"features","value":{"toll_traffic_cameras":false}}]"#.utf8)))
        XCTAssertFalse(off.allows(.tollTrafficCameras))
        XCTAssertTrue(off.allows(.speedLimits), "only tolls and webcams go")
        XCTAssertTrue(ClientCheckIn.configKeys.contains("features.toll_traffic_cameras"))
    }

    /// Each camera once per trip: leaving its zone and coming back (a stop, GPS wobble) does
    /// not say it again; a new trip does.
    func testEachCameraIsSpokenOncePerTrip() throws {
        let service = SpeedCameraService(session: OfflineURLProtocol.session, reportStore: MemoryStore())
        let pole = CLLocationCoordinate2D(latitude: 40.70, longitude: -73.90)
        // Reported heading east, so it faces west at oncoming traffic... drawn round, it covers
        // every way: a trap reported without a course.
        service.reportSpeedTrap(at: CLLocation(latitude: pole.latitude, longitude: pole.longitude))
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        let center = CameraAlertCenter(cameras: service, navigation: navigation)
        var said: [String] = []
        navigation.onAlert = { said.append($0) }
        var t = Date()
        func fix(metresEast: Double) {
            t = t.addingTimeInterval(1)
            let longitude = pole.longitude + metresEast / (111_320 * cos(pole.latitude * .pi / 180))
            center.update(with: CLLocation(coordinate: .init(latitude: pole.latitude, longitude: longitude), altitude: 0,
                                           horizontalAccuracy: 5, verticalAccuracy: 5, course: 270, speed: 10, timestamp: t))
        }
        fix(metresEast: 20)
        XCTAssertEqual(said.count, 1)
        fix(metresEast: 2_000)
        XCTAssertNil(center.current)
        fix(metresEast: 10)
        XCTAssertNotNil(center.current)
        XCTAssertEqual(said.count, 1, "not again on the same trip")
        navigation.start(route: RouteOption(coordinates: [pole, CLLocationCoordinate2D(latitude: 40.71, longitude: -73.90)],
                                            travelTime: 60, distanceMeters: 1_100, summary: "", transitSteps: []),
                         destinationName: "x", destinationCoordinate: CLLocationCoordinate2D(latitude: 40.71, longitude: -73.90))
        fix(metresEast: 2_000)
        fix(metresEast: 5)
        XCTAssertEqual(said.count, 2, "a new trip hears it again")
    }

    /// During a trip a toll warns only when it is on the road ahead: not one 60 m to the side
    /// (the expressway under the bridge), not one already behind.
    func testTollsWarnOnlyOnTheRouteAhead() {
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        let start = CLLocationCoordinate2D(latitude: 40.60, longitude: -74.05)
        func east(_ metres: Double, north: Double = 0) -> CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: start.latitude + north / 111_320,
                                   longitude: start.longitude + metres / (111_320 * cos(start.latitude * .pi / 180)))
        }
        var now = Date()
        navigation.clock = { now }
        navigation.start(route: RouteOption(coordinates: [start, east(3_000)], travelTime: 200, distanceMeters: 3_000, summary: "", transitSteps: []),
                         destinationName: "x", destinationCoordinate: east(3_000))
        navigation.update(with: CLLocation(coordinate: east(500), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        now = now.addingTimeInterval(0.1)
        let ahead = toll(1, east(800).latitude, east(800).longitude)
        let beside = toll(2, east(800, north: 60).latitude, east(800, north: 60).longitude)
        let behind = toll(3, east(300).latitude, east(300).longitude)
        let radar = SpeedCamera(id: UUID(), coordinate: east(900, north: 60), headingDegrees: 270, beamAngle: 60,
                                rangeMeters: 200, type: .fixedRadar)
        let alertable = CameraAlertCenter.alertable([ahead, beside, behind, radar], navigation: navigation, speed: 20)
        XCTAssertEqual(alertable.map(\.id), [ahead.id, radar.id])
    }
}

// MARK: - Traffic signals

@MainActor
final class TrafficSignalCapTests: XCTestCase {
    private func signals(_ count: Int, from start: Int64 = 0) -> [TrafficSignal] {
        (0..<count).map { TrafficSignal(id: start + Int64($0), latitude: 40.7, longitude: -73.9, kind: .light, isAllWay: nil) }
    }

    private let box = TrafficSignalService.Box(south: 40.6, west: -74.0, north: 40.9, east: -73.7)

    func testAnswerUnderTheCapIsComplete() async throws {
        let collected = await TrafficSignalService.collect(box, cap: 100) { _ in self.signals(40) }
        let result = try XCTUnwrap(collected)
        XCTAssertTrue(result.complete)
        XCTAssertEqual(result.signals.count, 40)
    }

    /// Manhattan: the whole box hits Overpass's cap, so it is asked again in quarters, which
    /// each fit: the merged answer is complete and may be stored.
    func testAnswerAtTheCapIsAskedAgainInQuarters() async throws {
        var asked: [TrafficSignalService.Box] = []
        let collected = await TrafficSignalService.collect(box, cap: 100) { part in
            asked.append(part)
            return part == self.box ? self.signals(100) : self.signals(30, from: Int64(asked.count) * 1_000)
        }
        let result = try XCTUnwrap(collected)
        XCTAssertEqual(asked.count, 5, "the box, then its four quarters")
        XCTAssertTrue(result.complete)
        XCTAssertEqual(result.signals.count, 120)
    }

    /// A quarter still at the cap: what there is is shown, but it is not the whole area and is
    /// not written down as such.
    func testQuarterStillAtTheCapIsIncomplete() async throws {
        var first = true
        let collected = await TrafficSignalService.collect(box, cap: 100) { part in
            if part == self.box { return self.signals(100) }
            defer { first = false }
            return first ? self.signals(100, from: 10_000) : self.signals(10, from: 20_000)
        }
        let result = try XCTUnwrap(collected)
        XCTAssertFalse(result.complete)
    }

    func testQuartersCoverTheBox() {
        let quarters = box.quarters
        XCTAssertEqual(quarters.count, 4)
        XCTAssertEqual(quarters.map(\.south).min(), box.south)
        XCTAssertEqual(quarters.map(\.north).max(), box.north)
        XCTAssertEqual(quarters.map(\.west).min(), box.west)
        XCTAssertEqual(quarters.map(\.east).max(), box.east)
    }
}

// MARK: - Speed limits, ornaments, fixes

@MainActor
final class SpeedLimitClockTests: XCTestCase {
    /// With no fix at all for 45 s (GPS lost), the sign comes down on the service's own clock.
    func testLimitExpiresByClockWithoutFixes() {
        let service = SpeedLimitService()
        var now = Date()
        service.now = { now }
        service.setLimitForTesting(80)
        var told = false
        service.onExpire = { told = true }
        now = now.addingTimeInterval(30)
        service.expireByClock()
        XCTAssertEqual(service.speedLimitKph, 80)
        now = now.addingTimeInterval(20)
        service.expireByClock()
        XCTAssertNil(service.speedLimitKph)
        XCTAssertTrue(told)
    }
}

final class OrnamentAndFixScreeningTests: XCTestCase {
    func testStatusColumnInsetOnlyInPortrait() {
        typealias Surface = MapOrnamentLayout
        XCTAssertEqual(Surface.statusColumnInset(safeTrailing: 64, size: CGSize(width: 400, height: 860)), 64)
        XCTAssertEqual(Surface.statusColumnInset(safeTrailing: 59, size: CGSize(width: 860, height: 400)), 0, "a notch in landscape")
        XCTAssertEqual(Surface.statusColumnInset(safeTrailing: 0, size: CGSize(width: 400, height: 860)), 0)
        XCTAssertEqual(Surface.ornamentMargin(44, statusColumn: 64), 8, "never closer than 8 pt")
        XCTAssertEqual(Surface.ornamentMargin(44, statusColumn: 0), 44)
    }

    func testLocationScreening() {
        let now = Date()
        func fix(_ metresNorth: Double, age: Double, accuracy: Double = 5) -> CLLocation {
            CLLocation(coordinate: .init(latitude: 40.7 + metresNorth / 111_320, longitude: -73.9), altitude: 0,
                       horizontalAccuracy: accuracy, verticalAccuracy: 5, timestamp: now.addingTimeInterval(-age))
        }
        XCTAssertEqual(LocationManager.screen(fix(0, age: 120), previous: nil, now: now, lastRejected: nil), .stale,
                       "a cached first fix minutes old is not the first thing believed")
        XCTAssertEqual(LocationManager.screen(fix(0, age: 1), previous: nil, now: now, lastRejected: nil), .accept)
        XCTAssertEqual(LocationManager.screen(fix(10, age: 2), previous: fix(0, age: 1), now: now, lastRejected: nil), .outOfOrder)
        XCTAssertEqual(LocationManager.screen(fix(500, age: 0), previous: fix(0, age: 2), now: now, lastRejected: nil), .jump)
        XCTAssertEqual(LocationManager.screen(fix(500, age: 0), previous: fix(0, age: 2), now: now, lastRejected: fix(490, age: 1)), .accept,
                       "a jump that agrees with the fix refused before it is believed")
        XCTAssertEqual(LocationManager.screen(fix(300, age: 0, accuracy: 300), previous: fix(0, age: 1), now: now, lastRejected: nil),
                       .accept, "within the two fixes' own doubt")
    }
}
