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
        configuration.protocolClasses = [OfflineURLProtocol.self] + (configuration.protocolClasses ?? []).filter { $0 == BlockGoogleURLProtocol.self }
        return URLSession(configuration: configuration)
    }
}

// MARK: - Lanes

/// The lane row only from the route's own junction, and the right lanes lit.
final class LaneVerificationTests: XCTestCase {
    @MainActor
    func testDisplacedRightForkCannotOverrideNamedSlightLeft() throws {
        let junction = at(0, 300)
        let approach = (0...15).map { at(0, Double($0) * 20) }
        let exit = [junction, at(-9, 330), at(11, 351)] + (1...15).map { at(11, 351 + Double($0) * 20) }
        let maneuver = AppleRoutesService.maneuver(approaching: approach, leaving: exit)
        XCTAssertEqual(maneuver, "TURN_SLIGHT_LEFT")
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(approach + exit.dropFirst(), pivot: 15, around: junction))
        XCTAssertEqual(LaneGuidanceService.effectiveManeuver(maneuver, trace: trace), "TURN_SLIGHT_LEFT")
        XCTAssertEqual(LaneGuidanceService.effectiveManeuver(nil, trace: trace), "SLIGHT_RIGHT")
        let lanes = #"[{"valid":false,"indications":["straight"]},{"valid":true,"active":true,"indications":["slight right"],"valid_indication":"slight right"}]"#
        let fork = node(at(0, 277), bearings: [0, 9, 180], into: 2, out: 1, lanes: lanes, entry: [true, true, false])
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: response(trace: trace, [fork]), at: junction, trace: trace)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .notMatched)
        }
    }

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

    /// With a trace, every point matched where it was sent, in one matching.
    private func response(trace: LaneGuidanceService.Trace? = nil, _ intersections: [String]) -> Data {
        let tracepoints = trace.map { trace in
            #","tracepoints":["# + trace.path.map { #"{"location":[\#($0.longitude),\#($0.latitude)],"matchings_index":0}"# }
                .joined(separator: ",") + "]"
        } ?? ""
        return Data("""
        {"code":"Ok","matchings":[{"legs":[{"steps":[{"intersections":[\(intersections.joined(separator: ","))]}]}]}]\(tracepoints)}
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
        let data = response(trace: trace, [node(turn.junction, bearings: [0, 90, 180, 270], into: 2, out: 1, lanes: rightLanes)])
        XCTAssertEqual(try LaneGuidanceService.mapboxRaw(from: data, at: turn.junction, trace: trace), "mapbox:straight|right*")
    }

    /// The same place, but Mapbox's way out is west: another arm, not this turn. Not matched,
    /// which is remembered for a week, never stored as "no lanes".
    func testNodeWhoseWayOutIsNotTheRoutesIsNotMatched() throws {
        let turn = rightTurn
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(turn.route, pivot: turn.pivot, around: turn.junction))
        let data = response(trace: trace, [node(turn.junction, bearings: [0, 90, 180, 270], into: 2, out: 3, lanes: rightLanes)])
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
        let data = response(trace: trace, [
            node(at(0, 280), bearings: [0, 90, 180, 270], into: 2, out: 0, lanes: leftLanes, entry: [true, true, false, false]),
            node(junction, bearings: [0, 90, 180, 270], into: 2, out: 3, entry: [false, false, false, true]),
        ])
        XCTAssertEqual(try LaneGuidanceService.mapboxRaw(from: data, at: junction, trace: trace), "mapbox:left*|straight")
    }

    /// The same divided crossing, but Mapbox split the trace just before the turn: the lender
    /// is the last node of the first matching, the turn (verified, every point matched in the
    /// second) has no row of its own. The row is not borrowed across the split.
    func testNoRowIsBorrowedFromTheMatchingBeforeASplit() throws {
        let approach = (0...15).map { at(0, Double($0) * 20) }
        let exit = (1...15).map { at(-Double($0) * 20, 300) }
        let junction = at(0, 300)
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(approach + exit, pivot: 15, around: junction))
        let leftLanes = #"[{"valid":true,"indications":["left"]},{"valid":false,"indications":["straight"]}]"#
        let lender = node(at(0, 280), bearings: [0, 90, 180, 270], into: 2, out: 0, lanes: leftLanes, entry: [true, true, false, false])
        let turnNode = node(junction, bearings: [0, 90, 180, 270], into: 2, out: 3, entry: [false, false, false, true])
        let points = trace.path.map { #"{"location":[\#($0.longitude),\#($0.latitude)],"matchings_index":1}"# }.joined(separator: ",")
        let data = Data(#"{"code":"Ok","matchings":[{"legs":[{"steps":[{"intersections":[\#(lender)]}]}]},{"legs":[{"steps":[{"intersections":[\#(turnNode)]}]}]}],"tracepoints":[\#(points)]}"#.utf8)
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: junction, trace: trace)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .inconclusive)
        }
    }

    /// With two matchings, a point that does not say which one it is in verifies nothing.
    func testUnlabelledPointsInASplitAnswerVerifyNothing() throws {
        let turn = rightTurn
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(turn.route, pivot: turn.pivot, around: turn.junction))
        let points = trace.path.map { #"{"location":[\#($0.longitude),\#($0.latitude)]}"# }.joined(separator: ",")
        let junctionNode = node(turn.junction, bearings: [0, 90, 180, 270], into: 2, out: 1, lanes: rightLanes)
        let data = Data(#"{"code":"Ok","matchings":[{"legs":[{"steps":[{"intersections":[\#(junctionNode)]}]}]},{"legs":[{"steps":[{"intersections":[]}]}]}],"tracepoints":[\#(points)]}"#.utf8)
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: turn.junction, trace: trace)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .inconclusive)
        }
    }

    /// Two ordinary two-way streets 25 m apart (both directions enterable): separate junctions,
    /// whatever their bearings; the first street's row is not the second's.
    func testTwoNearbyTwoWayStreetsDoNotShareARow() throws {
        let turn = rightTurn
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(turn.route, pivot: turn.pivot, around: turn.junction))
        let throughRight = #"[{"valid":false,"indications":["straight"]},{"valid":true,"active":true,"indications":["straight","right"]}]"#
        let data = response(trace: trace, [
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
        let data = response(trace: trace, [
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
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: response(trace: trace, [bare]), at: turn.junction, trace: trace)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .notMatched)
        }
    }

    /// A separate street crossing between the entry node and the turn: two junctions, so the
    /// entry node's row is not this turn's.
    func testNoBorrowingAcrossAStreetInBetween() throws {
        let turn = rightTurn
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(turn.route, pivot: turn.pivot, around: turn.junction))
        let data = response(trace: trace, [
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
        let data = response(trace: trace, [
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
        let data = response(trace: trace, [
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

    @MainActor
    func testNearbySplitChecksAnnouncedTurnAndValidIndication() throws {
        let junction = at(0, 300)
        let route = (0...30).map { at(Double(max(0, $0 - 15)) * 3, Double($0) * 20) }
        func row(_ maneuver: String, north: Double, arrow: String, valid: String) throws -> String? {
            let trace = try XCTUnwrap(LaneGuidanceService.junction(route: route, pivot: 15, at: junction,
                                                                  maneuver: maneuver, bearing: nil)).trace
            let lanes = #"[{"valid":false,"indications":["straight"]},{"valid":true,"active":true,"indications":["\#(arrow)"],"valid_indication":"\#(valid)"}]"#
            let fork = node(at(0, north), bearings: [0, 9, 180], into: 2, out: 1, lanes: lanes, entry: [true, true, false])
            return try LaneGuidanceService.mapboxRaw(from: response(trace: trace, [fork]), at: junction, trace: trace)
        }
        XCTAssertThrowsError(try row("TURN_SLIGHT_LEFT", north: 281, arrow: "slight right", valid: "slight right")) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .notMatched)
        }
        for north in [281.0, 277.0] {
            let raw = try XCTUnwrap(row("TURN_SLIGHT_RIGHT", north: north, arrow: "left", valid: "slight right"))
            let lanes = LaneGuidanceService.parse(raw, for: "TURN_SLIGHT_RIGHT")
            XCTAssertEqual(lanes.filter(\.isRecommended).map(\.indications), [[.slightRight]])
            XCTAssertThrowsError(try row("TURN_SLIGHT_RIGHT", north: north, arrow: "right", valid: "left"))
            XCTAssertThrowsError(try row("TURN_SLIGHT_RIGHT", north: north, arrow: "left", valid: "straight"))
        }
        XCTAssertTrue(LaneGuidanceService.parse("mapbox:straight|left*", for: "TURN_SLIGHT_RIGHT").isEmpty)
    }

    @MainActor
    func testExitSplit23MetresBeforeApplePivotUsesOnlyVerifiedRightLane() throws {
        let junction = at(0, 300)
        let route = (0...30).map { at(Double(max(0, $0 - 15)) * 3, Double($0) * 20) }
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(route, pivot: 15, around: junction))
        let lanes = #"[{"valid":false,"indications":["straight"]},{"valid":false,"indications":["straight"]},{"valid":true,"active":true,"indications":["straight","slight right"]}]"#
        func split(_ east: Double, _ north: Double, entry: [Bool] = [true, true, false]) -> String {
            node(at(east, north), bearings: [0, 9, 180], into: 2, out: 1, lanes: lanes, entry: entry)
        }
        func row(_ nodes: [String]) throws -> String? {
            try LaneGuidanceService.mapboxRaw(from: response(trace: trace, nodes), at: junction, trace: trace)
        }
        // The matched line bends right but the original Apple step announced left.
        let opposed = try XCTUnwrap(LaneGuidanceService.junction(route: route, pivot: 15, at: junction,
                                                                 maneuver: "TURN_SLIGHT_LEFT", bearing: nil))
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: response(trace: opposed.trace, [split(0, 277)]),
                                                               at: junction, trace: opposed.trace))
        let raw = try XCTUnwrap(row([split(0, 277)]))
        XCTAssertEqual(LaneGuidanceService.parse(raw, for: nil).map(\.isRecommended), [false, false, true])
        let straight = split(0, 277).replacingOccurrences(of: #""active":true"#,
                                                          with: #""active":true,"valid_indication":"straight""#)
        XCTAssertThrowsError(try row([straight]))
        XCTAssertThrowsError(try row([split(0, 269)]))
        XCTAssertThrowsError(try row([split(10, 277)]))
        XCTAssertThrowsError(try row([split(0, 277, entry: [false, true, false])]))
        XCTAssertThrowsError(try row([split(0, 277), split(0, 274)]))
        XCTAssertThrowsError(try row([node(at(0, 277), bearings: [0, 90, 180], into: 2, out: 0,
                                           lanes: lanes, entry: [true, true, false])]))
    }

    func testEarlierForkCannotSupplyStraightLanesForUpcomingSlightRight() throws {
        let junction = at(0, 300)
        let route = (0...30).map { at(Double(max(0, $0 - 15)) * 3, Double($0) * 20) }
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(route, pivot: 15, around: junction))
        XCTAssertEqual(LaneGuidanceService.effectiveManeuver(nil, trace: trace), "SLIGHT_RIGHT")
        let lanes = #"[{"valid":true,"active":true,"indications":["straight"]},{"valid":false,"indications":["slight right"]}]"#
        func row(_ bearings: [Int], out: Int, entry: [Bool]? = [true, true, false]) throws -> String? {
            let earlier = node(at(0, 277), bearings: bearings, into: 2, out: out, lanes: lanes, entry: entry)
            return try LaneGuidanceService.mapboxRaw(from: response(trace: trace, [earlier]), at: junction, trace: trace)
        }
        XCTAssertThrowsError(try row([0, 35, 180], out: 0)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .notMatched)
        }
        XCTAssertThrowsError(try row([0, 9, 180], out: 1)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .inconclusive)
        }
        XCTAssertThrowsError(try row([0, 9, 180], out: 1, entry: nil))
        XCTAssertThrowsError(try row([0, 9, 180], out: 1, entry: [true, true]))
    }

    @MainActor
    func testCityAndHighwayVisibilityRequiresCurrentOnRouteStep() {
        let service = LaneGuidanceService(session: OfflineURLProtocol.session)
        let trip = UUID()
        for (step, speed, distance) in [(1, 10.0, 400.0), (2, 22.0, 800.0)] {
            service.updateVisibility(tripID: trip, step: step, distance: distance + 1, speed: speed, suppressed: false)
            XCTAssertNil(service.shownKey)
            service.updateVisibility(tripID: trip, step: step, distance: distance, speed: speed, suppressed: false)
            XCTAssertEqual(service.shownKey, .init(trip: trip, step: step))
            XCTAssertNil(service.visibleLanes(forTrip: trip, step: step), "No placeholder before lane data arrives")
            service.updateVisibility(tripID: trip, step: step, distance: 100, speed: speed, suppressed: true)
            XCTAssertNil(service.shownKey)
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
        let data = response(trace: trace, [node(displaced, bearings: [3, 183, 270], into: 1, out: 0, lanes: lanes)])
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: junction, trace: trace)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .displaced)
        }
        // A split node (two shallow ways out) 15 m on: the fork's own gore, placed differently
        // by the two maps. Taken.
        let split = response(trace: trace, [node(displaced, bearings: [3, 183, 350], into: 1, out: 0, lanes: lanes, entry: [true, false, true])])
        XCTAssertNoThrow(try LaneGuidanceService.mapboxRaw(from: split, at: junction, trace: trace))
        // Two shallow legs, but the second is a one-way feeder coming in: no split. Refused.
        let feeder = response(trace: trace, [node(displaced, bearings: [3, 183, 350], into: 1, out: 0, lanes: lanes, entry: [true, false, false])])
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: feeder, at: junction, trace: trace)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .displaced)
        }
        let atJunction = response(trace: trace, [node(junction, bearings: [3, 180, 270], into: 1, out: 0, lanes: lanes)])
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
        let data = response(trace: trace, [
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

    /// Sent with the route's trace, an answer without tracepoints cannot have its arm checked:
    /// no strip (retried), never one taken on the node's bearings alone.
    func testAnswerWithoutTracepointsIsInconclusive() throws {
        let turn = rightTurn
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(turn.route, pivot: turn.pivot, around: turn.junction))
        let data = response([node(turn.junction, bearings: [0, 90, 180, 270], into: 2, out: 1, lanes: rightLanes)])
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: turn.junction, trace: trace)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .inconclusive)
        }
    }

    /// Mapbox split the trace at the junction: the points past it are in another matching and
    /// say nothing about this junction's arm. No strip.
    func testPointsInAnotherMatchingDoNotVerifyTheArm() throws {
        let turn = rightTurn
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(turn.route, pivot: turn.pivot, around: turn.junction))
        let geometry = RouteGeometry(trace.path)
        let points = trace.path.map { c -> String in
            let past = (geometry.bestCandidate(for: c)?.along ?? 0) > trace.pivotAlong + 5
            return #"{"location":[\#(c.longitude),\#(c.latitude)],"matchings_index":\#(past ? 1 : 0)}"#
        }.joined(separator: ",")
        let junctionNode = node(turn.junction, bearings: [0, 90, 180, 270], into: 2, out: 1, lanes: rightLanes)
        let data = Data(#"{"code":"Ok","matchings":[{"legs":[{"steps":[{"intersections":[\#(junctionNode)]}]}]},{"legs":[{"steps":[{"intersections":[]}]}]}],"tracepoints":[\#(points)]}"#.utf8)
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: turn.junction, trace: trace)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .inconclusive)
        }
    }

    /// Every probe where the arms part was dropped; two further on (where the arms have
    /// rejoined) matched in place. Nothing says which arm Mapbox took there: no strip.
    func testDroppedProbesWhereTheArmsPartAreInconclusive() throws {
        let turn = rightTurn
        let trace = try XCTUnwrap(LaneGuidanceService.junctionTrace(turn.route, pivot: turn.pivot, around: turn.junction))
        let geometry = RouteGeometry(trace.path)
        let points = trace.path.map { c -> String in
            let along = geometry.bestCandidate(for: c)?.along ?? 0
            let dropped = along > trace.pivotAlong + 10 && along <= trace.pivotAlong + 170
            return dropped ? "null" : #"{"location":[\#(c.longitude),\#(c.latitude)],"matchings_index":0}"#
        }.joined(separator: ",")
        let junctionNode = node(turn.junction, bearings: [0, 90, 180, 270], into: 2, out: 1, lanes: rightLanes)
        let data = Data(#"{"code":"Ok","matchings":[{"legs":[{"steps":[{"intersections":[\#(junctionNode)]}]}]}],"tracepoints":[\#(points)]}"#.utf8)
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: turn.junction, trace: trace)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .inconclusive)
        }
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

    /// Two overlapping areas hold the same gantry under the same lowest id, each with its own
    /// share of the lanes (the booth on the driven carriageway only in the second). Both shares
    /// survive whichever area comes first, a lane bridging two groups joins them, and the
    /// warning is said once as the areas load and reorder.
    func testOverlappingAreasPoolAGantrysLanesAndSayItOnce() {
        func north(_ metres: Double) -> (Double, Double) { (40.60 + metres / 111_320, -74.05) }
        let a = SpeedCameraService.mergingTollLanes([toll(1, north(0).0, north(0).1), toll(5, north(100).0, north(100).1)])
        let b = SpeedCameraService.mergingTollLanes([toll(1, north(0).0, north(0).1), toll(7, north(-120).0, north(-120).1)])
        let booth = CLLocationCoordinate2D(latitude: north(-120).0, longitude: north(-120).1)
        for areas in [[a, b], [b, a]] {
            let shown = SpeedCameraService.combined(reports: [], areas: areas, traffic: [], trafficAreas: [], tollsAndTraffic: true)
            XCTAssertEqual(shown.map(\.id), [SpeedCamera.stableID(osmNodeID: 1)])
            XCTAssertTrue(shown.first?.points.contains { RadarGeometry.distance(from: $0, to: booth) < 1 } ?? false,
                          "the driven carriageway's booth is kept")
        }
        // Three groups in a row, 140 m apart: the middle one bridges the other two.
        let chain = SpeedCameraService.mergingTollLanes([toll(3, north(0).0, north(0).1), toll(4, north(280).0, north(280).1),
                                                         toll(9, north(140).0, north(140).1)])
        XCTAssertEqual(chain.map(\.id), [SpeedCamera.stableID(osmNodeID: 3)])

        let service = SpeedCameraService(session: OfflineURLProtocol.session, reportStore: MemoryStore())
        let here = CLLocationCoordinate2D(latitude: north(-30).0, longitude: north(-30).1)
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        let center = CameraAlertCenter(cameras: service, navigation: navigation)
        var said: [NavigationAlert] = []
        navigation.onAlert = { _, alert in said.append(alert) }
        var t = Date()
        func fix() {
            t = t.addingTimeInterval(1)
            center.update(with: CLLocation(coordinate: here, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 0, speed: 10, timestamp: t))
        }
        let keyA = SpeedCameraService.tileKey(for: here)
        let keyB = SpeedCameraService.tileKey(for: CLLocationCoordinate2D(latitude: here.latitude + 0.05, longitude: here.longitude))
        service.holdAreaForTesting(a, key: keyA)
        fix()
        service.holdAreaForTesting(b, key: keyB)
        fix()
        service.holdAreaForTesting(a, key: keyA)
        fix()
        XCTAssertEqual(service.cameras.filter(\.type.isToll).count, 1)
        XCTAssertEqual(said, [.camera(.tollGantry)], "one gantry, one warning")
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
        var said: [NavigationAlert] = []
        navigation.onAlert = { _, alert in said.append(alert) }
        var t = Date()
        func fix(metresEast: Double) {
            t = t.addingTimeInterval(1)
            let longitude = pole.longitude + metresEast / (111_320 * cos(pole.latitude * .pi / 180))
            center.update(with: CLLocation(coordinate: .init(latitude: pole.latitude, longitude: longitude), altitude: 0,
                                           horizontalAccuracy: 5, verticalAccuracy: 5, course: 270, speed: 10, timestamp: t))
        }
        fix(metresEast: 20)
        XCTAssertEqual(said, [.camera(.speedTrap)])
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

    /// A route MapKit says is toll-free warns of no toll, even one on its line (the Express Toll
    /// Lanes' gantries, 25-30 m off I-95's free lanes); one it says has tolls, or one nobody
    /// said about, still judges by the line.
    func testTollFreeRouteWarnsOfNoToll() {
        let start = CLLocationCoordinate2D(latitude: 40.60, longitude: -74.05)
        func east(_ metres: Double) -> CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: start.latitude,
                                   longitude: start.longitude + metres / (111_320 * cos(start.latitude * .pi / 180)))
        }
        let gantry = toll(1, east(800).latitude, east(800).longitude)
        let radar = SpeedCamera(id: UUID(), coordinate: east(900), headingDegrees: 270, beamAngle: 60,
                                rangeMeters: 200, type: .fixedRadar)
        for (hasTolls, expected) in [(false, [radar.id]), (true, [gantry.id, radar.id]), (nil, [gantry.id, radar.id])] as [(Bool?, [UUID])] {
            let navigation = NavigationViewModel()
            navigation.coastsAutomatically = false
            var now = Date()
            navigation.clock = { now }
            var route = RouteOption(coordinates: [start, east(3_000)], travelTime: 200, distanceMeters: 3_000, summary: "", transitSteps: [])
            route.hasTolls = hasTolls
            navigation.start(route: route, destinationName: "x", destinationCoordinate: east(3_000))
            navigation.update(with: CLLocation(coordinate: east(500), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 20, timestamp: now))
            now = now.addingTimeInterval(0.1)
            XCTAssertEqual(CameraAlertCenter.alertable([gantry, radar], navigation: navigation, speed: 20).map(\.id), expected,
                           "hasTolls \(String(describing: hasTolls))")
        }
    }

    /// A tolled trip (the Fort McHenry Tunnel) past the Express Toll Lanes: their gantry 28 m off
    /// the free lanes is not this trip's toll; one on the line is.
    func testParallelTollLaneGantryIsNotOnATolledRoute() {
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        let start = CLLocationCoordinate2D(latitude: 39.30, longitude: -76.55)
        func east(_ metres: Double, north: Double = 0) -> CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: start.latitude + north / 111_320,
                                   longitude: start.longitude + metres / (111_320 * cos(start.latitude * .pi / 180)))
        }
        var now = Date()
        navigation.clock = { now }
        var route = RouteOption(coordinates: [start, east(3_000)], travelTime: 200, distanceMeters: 3_000, summary: "", transitSteps: [])
        route.hasTolls = true
        navigation.start(route: route, destinationName: "x", destinationCoordinate: east(3_000))
        navigation.update(with: CLLocation(coordinate: east(500), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 20, timestamp: now))
        now = now.addingTimeInterval(0.1)
        let expressLane = toll(1, east(800, north: 28).latitude, east(800, north: 28).longitude)
        let onTheLine = toll(2, east(900, north: 6).latitude, east(900, north: 6).longitude)
        XCTAssertEqual(CameraAlertCenter.alertable([expressLane, onTheLine], navigation: navigation, speed: 20).map(\.id), [onTheLine.id])
    }

    /// A wide gantry whose lowest id is the far carriageway's booth, 60 m off the route, with a
    /// lane of it on the route: merged (through `combined`, as on the map) it still warns, from
    /// the lane on the route, under the group's id.
    func testMergedTollWarnsFromItsLaneOnTheRoute() {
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
        let farBooth = toll(1, east(800, north: 60).latitude, east(800, north: 60).longitude)
        let laneOnRoute = toll(2, east(805).latitude, east(805).longitude)
        let shown = SpeedCameraService.combined(reports: [], areas: [[laneOnRoute], [farBooth]], traffic: [], trafficAreas: [], tollsAndTraffic: true)
        XCTAssertEqual(shown.map(\.id), [farBooth.id], "one toll, the lowest id")
        let alertable = CameraAlertCenter.alertable(shown, navigation: navigation, speed: 20)
        XCTAssertEqual(alertable.map(\.id), [farBooth.id])
        XCTAssertEqual(alertable.first.map { RadarGeometry.distance(from: $0.coordinate, to: east(805)) } ?? .infinity, 0, accuracy: 1,
                       "judged from the lane on the route")
    }

    /// Two halves of a gantry held in two areas whose representatives are 180 m apart, but
    /// whose lanes are 80 m apart: one toll.
    func testGantryHalvesMeetThroughTheirLanes() {
        func north(_ metres: Double) -> (Double, Double) { (40.60 + metres / 111_320, -74.05) }
        let a = SpeedCameraService.mergingTollLanes([toll(1, north(0).0, north(0).1), toll(5, north(100).0, north(100).1)])
        let b = SpeedCameraService.mergingTollLanes([toll(3, north(180).0, north(180).1)])
        let shown = SpeedCameraService.combined(reports: [], areas: [a, b], traffic: [], trafficAreas: [], tollsAndTraffic: true)
        XCTAssertEqual(shown.map(\.id), [SpeedCamera.stableID(osmNodeID: 1)])
    }

    /// Gantries every 140 m along a ramp each touch the next, but are not one toll: a group
    /// never spreads more than 400 m from its representative.
    func testTollsAlongARampDoNotChainIntoOne() {
        let gantries = (0..<8).map { toll(Int64($0 + 1), 40.60 + Double($0) * 140 / 111_320, -74.05) }
        let merged = SpeedCameraService.mergingTollLanes(gantries)
        XCTAssertGreaterThan(merged.count, 1)
        XCTAssertTrue(merged.allSatisfy { camera in
            camera.members.allSatisfy { RadarGeometry.distance(from: camera.coordinate, to: $0) <= SpeedCameraService.tollGroupMetres }
        })
    }

    /// The car's banner path: with Tower's switch off no toll may warn, on a trip or off one.
    func testAlertableDropsTollsWithTheSwitchOff() throws {
        let saved = RemoteFlags.config
        defer { RemoteFlags.set(saved) }
        RemoteFlags.set(try XCTUnwrap(RemoteConfig.parse(Data(#"[{"key":"features","value":{"toll_traffic_cameras":false}}]"#.utf8))))
        let navigation = NavigationViewModel()
        let radar = SpeedCamera(id: UUID(), coordinate: .init(latitude: 40.7, longitude: -73.9), headingDegrees: 0, beamAngle: 360,
                                rangeMeters: 200, type: .fixedRadar)
        let alertable = CameraAlertCenter.alertable([toll(1, 40.7, -73.9), radar], navigation: navigation, speed: 10)
        XCTAssertEqual(alertable.map(\.type), [.fixedRadar])
    }

    /// A toll warning up when Tower turns the switch off goes on the next fix, and the toll
    /// leaves the map list then too, not when the car next changes area.
    func testSwitchTurnedOffTakesDownAnActiveTollWarning() throws {
        let saved = RemoteFlags.config
        defer { RemoteFlags.set(saved) }
        RemoteFlags.set(.normal)
        let service = SpeedCameraService(session: OfflineURLProtocol.session, reportStore: MemoryStore())
        let gantry = toll(1, 40.70, -73.90)
        let here = CLLocationCoordinate2D(latitude: 40.70, longitude: -73.9006)
        service.holdAreaForTesting([gantry], key: SpeedCameraService.tileKey(for: here))
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        let center = CameraAlertCenter(cameras: service, navigation: navigation)
        var t = Date()
        func fix() {
            t = t.addingTimeInterval(1)
            center.update(with: CLLocation(coordinate: here, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                           course: 90, speed: 10, timestamp: t))
        }
        fix()
        XCTAssertEqual(center.current?.camera.type, .tollGantry)
        RemoteFlags.set(try XCTUnwrap(RemoteConfig.parse(Data(#"[{"key":"features","value":{"toll_traffic_cameras":false}}]"#.utf8))))
        XCTAssertFalse(service.cameras.contains { $0.type.isToll }, "gone at once, parked, before any fix")
        XCTAssertNil(center.current, "the banner too, before any fix")
        fix()
        XCTAssertNil(center.current)
        XCTAssertFalse(service.cameras.contains { $0.type.isToll })
        RemoteFlags.set(.normal)
        fix()
        XCTAssertTrue(service.cameras.contains { $0.type.isToll }, "back on the next fix")
    }

}

// MARK: - Traffic signals

@MainActor
final class TrafficSignalCapTests: XCTestCase {
    private func signals(_ count: Int, from start: Int64 = 0) -> [TrafficSignal] {
        (0..<count).map { TrafficSignal(id: start + Int64($0), latitude: 40.7, longitude: -73.9, kind: .light, isAllWay: nil) }
    }

    private func answer(_ count: Int, from start: Int64 = 0) -> TrafficSignalService.Answer {
        TrafficSignalService.Answer(signals: signals(count, from: start), elements: count)
    }

    private let box = TrafficSignalService.Box(south: 40.6, west: -74.0, north: 40.9, east: -73.7)

    func testAnswerUnderTheCapIsComplete() async throws {
        let collected = await TrafficSignalService.collect(box, cap: 100) { _ in self.answer(40) }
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
            return part == self.box ? self.answer(100) : self.answer(30, from: Int64(asked.count) * 1_000)
        }
        let result = try XCTUnwrap(collected)
        XCTAssertEqual(asked.count, 5, "the box, then its four quarters")
        XCTAssertTrue(result.complete)
        XCTAssertEqual(result.signals.count, 120)
    }

    /// One quarter fails: the three that came back are kept, with the capped first answer for
    /// the rest, and the whole is marked incomplete (shown, not stored as the area).
    func testAFailedQuarterKeepsTheOthers() async throws {
        var asked = 0
        let collected = await TrafficSignalService.collect(box, cap: 100) { part in
            asked += 1
            if part == self.box { return self.answer(100) }
            return asked == 2 ? nil : self.answer(30, from: Int64(asked) * 1_000)
        }
        let result = try XCTUnwrap(collected)
        XCTAssertFalse(result.complete)
        XCTAssertEqual(result.signals.count, 90 + 100, "three quarters and the first answer")
    }

    /// A quarter still at the cap is split once more; its sixteenths fit, so the whole is
    /// complete.
    func testQuarterAtTheCapIsSplitAgain() async throws {
        let firstQuarter = box.quarters[0]
        var asked = 0
        let collected = await TrafficSignalService.collect(box, cap: 100) { part in
            asked += 1
            if part == self.box || part == firstQuarter { return self.answer(100, from: Int64(asked) * 10_000) }
            return self.answer(10, from: Int64(asked) * 10_000)
        }
        let result = try XCTUnwrap(collected)
        XCTAssertEqual(asked, 1 + 4 + 4)
        XCTAssertTrue(result.complete)
        XCTAssertEqual(result.signals.count, 3 * 10 + 4 * 10)
    }

    /// Still at the cap two splits down: what there is is shown, but it is not the whole area
    /// and is not written down as such.
    func testSixteenthStillAtTheCapIsIncomplete() async throws {
        let collected = await TrafficSignalService.collect(box, cap: 100) { _ in self.answer(100) }
        let result = try XCTUnwrap(collected)
        XCTAssertFalse(result.complete)
    }

    /// A quarter that fails on the network is a failure to ask again soon, not an answer still
    /// at the cap (which waits long): the result says which.
    func testFailedQuarterIsReportedApartFromTheCap() async throws {
        let failing = box.quarters[2]
        let collected = await TrafficSignalService.collect(box, cap: 100) { part in
            if part == self.box { return self.answer(100) }
            return part == failing ? nil : self.answer(10, from: Int64(part.south * 1_000_000 + part.west * 1_000))
        }
        let result = try XCTUnwrap(collected)
        XCTAssertFalse(result.complete)
        XCTAssertTrue(result.partFailed)
        XCTAssertTrue(result.overCap)
        let cappedResult = await TrafficSignalService.collect(box, cap: 100) { _ in self.answer(100) }
        let capped = try XCTUnwrap(cappedResult)
        XCTAssertFalse(capped.partFailed, "still at the cap two splits down: not a failure")
    }

    /// Known to be over the cap: the quarters are asked for straight away, not the whole box
    /// again first.
    func testAreaKnownOverTheCapStartsFromItsQuarters() async throws {
        var asked: [TrafficSignalService.Box] = []
        let collected = await TrafficSignalService.collect(box, cap: 100, startSplit: true) { part in
            asked.append(part)
            return self.answer(10, from: Int64(asked.count) * 1_000)
        }
        let result = try XCTUnwrap(collected)
        XCTAssertFalse(asked.contains(box))
        XCTAssertEqual(asked.count, 4)
        XCTAssertTrue(result.complete)
    }

    /// The cap is judged on the elements Overpass sent: one it sent without a position (and so
    /// dropped) still counts, or a cut answer would pass for complete.
    func testCapCountsElementsBeforeAnyAreDropped() throws {
        var elements = (0..<99).map { #"{"type":"node","id":\#($0),"lat":40.7,"lon":-73.9,"tags":{"highway":"traffic_signals"}}"# }
        elements.append(#"{"type":"node","id":999}"#)
        let reply = Data(#"{"elements":[\#(elements.joined(separator: ","))]}"#.utf8)
        let answer = try XCTUnwrap(TrafficSignalService.parseAnswer(reply))
        XCTAssertEqual(answer.signals.count, 99)
        XCTAssertEqual(answer.elements, 100)
    }

    /// Overpass failing partway answers 200 with what it had and an error remark: a failed
    /// fetch, never the area.
    func testErrorRemarkIsAFailedFetch() {
        let reply = Data(#"{"elements":[{"type":"node","id":1,"lat":40.7,"lon":-73.9}],"remark":"runtime error: Query timed out in \"query\" at line 1 after 26 seconds."}"#.utf8)
        XCTAssertNil(TrafficSignalService.parseAnswer(reply))
        XCTAssertNotNil(TrafficSignalService.parseAnswer(Data(#"{"elements":[]}"#.utf8)))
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

    /// Accurate fixes keep coming while the car sits (or crawls) on a road no lookup confirms:
    /// the sign still comes down, at the confirmation ceiling.
    func testUnconfirmedLimitComesDownWhileCrawlingWithGoodFixes() {
        let service = SpeedLimitService()
        let start = Date()
        var now = start
        service.now = { now }
        service.setLimitForTesting(80)
        // 1.2 m/s: 180 m in 150 s, under the 200 m the distance rule needs.
        let step = 1.2 / (111_320 * cos(40.7 * .pi / 180))
        for t in stride(from: 1.0, through: 160, by: 1) {
            now = start.addingTimeInterval(t)
            service.expireIfUnconfirmed(at: CLLocation(coordinate: .init(latitude: 40.7, longitude: -73.9 + t * step), altitude: 0,
                                                       horizontalAccuracy: 5, verticalAccuracy: 5, course: 90, speed: 1.2,
                                                       timestamp: now))
            if t == 100 { XCTAssertEqual(service.speedLimitKph, 80, "up while it might still be right") }
        }
        XCTAssertNil(service.speedLimitKph, "the ceiling, once the car has moved")
    }

    /// Standing still for five minutes (a long light, a jam) with good fixes: the car has not
    /// left the road that was confirmed. The sign stays, and the shared servers are not polled.
    func testStoppedCarKeepsItsSignWithoutPolling() async {
        let service = SpeedLimitService(session: OfflineURLProtocol.session)
        let start = Date()
        var now = start
        service.now = { now }
        // Mid-Atlantic: no cached road data on the simulator to answer from.
        let here = CLLocation(latitude: 30.0, longitude: -60.0)
        // Confirmed here (the first call may look up once).
        service.setLimitForTesting(80)
        for t in stride(from: 1.0, through: 300, by: 1) {
            now = start.addingTimeInterval(t)
            await service.refreshIfNeeded(at: CLLocation(coordinate: here.coordinate, altitude: 0, horizontalAccuracy: 5,
                                                         verticalAccuracy: 5, course: -1, speed: 0, timestamp: now))
        }
        XCTAssertEqual(service.speedLimitKph, 80)
        XCTAssertLessThanOrEqual(service.lookupsStarted, 1)
    }

    /// A fix that may not confirm (the puck held on the route, the fix beside it) starts no
    /// lookup of any kind.
    func testFixThatMayNotConfirmStartsNoLookup() async {
        let service = SpeedLimitService(session: OfflineURLProtocol.session)
        await service.refreshIfNeeded(at: CLLocation(coordinate: .init(latitude: 30.0, longitude: -60.0), altitude: 0, horizontalAccuracy: 5,
                                                     verticalAccuracy: 5, course: 90, speed: 20, timestamp: Date()),
                                      onTrustedRoad: false, mayLookUp: false)
        XCTAssertEqual(service.lookupsStarted, 0)
    }
}

/// The speed sign is confirmed by a fix that itself matched the route, not by the grace a
/// lane strip gets for one outlier.
@MainActor
final class SpeedLimitPositionTests: XCTestCase {
    func testFrontageRoadFixDoesNotConfirmTheHighway() {
        let start = CLLocationCoordinate2D(latitude: 40.60, longitude: -74.05)
        func east(_ metres: Double, north: Double = 0) -> CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: start.latitude + north / 111_320,
                                   longitude: start.longitude + metres / (111_320 * cos(start.latitude * .pi / 180)))
        }
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        var now = Date()
        navigation.clock = { now }
        navigation.start(route: RouteOption(coordinates: [start, east(3_000)], travelTime: 200, distanceMeters: 3_000, summary: "", transitSteps: []),
                         destinationName: "x", destinationCoordinate: east(3_000))
        for t in 0...4 {
            now = now.addingTimeInterval(1)
            navigation.update(with: CLLocation(coordinate: east(500 + Double(t) * 20), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 20, timestamp: now))
        }
        XCTAssertTrue(navigation.isFixMeasuredOnRoute)
        now = now.addingTimeInterval(1)
        let frontage = CLLocation(coordinate: east(600, north: 45), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                  course: 90, speed: 20, timestamp: now)
        navigation.update(with: frontage)
        XCTAssertFalse(navigation.isFixMeasuredOnRoute)
        XCTAssertFalse(navigation.speedLimitMayLookUp, "the puck is on the highway; nothing is confirmed from the frontage road")
        let position = navigation.speedLimitPosition(for: frontage)
        XCTAssertEqual(position.coordinate.latitude, frontage.coordinate.latitude, accuracy: 1e-9, "looked up where the fix is")
    }
}

final class OrnamentAndFixScreeningTests: XCTestCase {
    func testStatusColumnIsOneSided() {
        typealias Surface = MapOrnamentLayout
        XCTAssertEqual(Surface.statusColumnInset(safeLeading: 0, safeTrailing: 64), 64, "closed Duo, upright")
        XCTAssertEqual(Surface.statusColumnInset(safeLeading: 0, safeTrailing: 84), 84, "open Duo, on its side")
        XCTAssertEqual(Surface.statusColumnInset(safeLeading: 59, safeTrailing: 59), 0, "a notch in landscape")
        XCTAssertEqual(Surface.statusColumnInset(safeLeading: 0, safeTrailing: 0), 0)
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
        XCTAssertEqual(LocationManager.screen(fix(1_500, age: 0), previous: fix(0, age: 2), now: now, lastRejected: nil), .jump)
        XCTAssertEqual(LocationManager.screen(fix(1_500, age: 0), previous: fix(0, age: 2), now: now, lastRejected: fix(1_490, age: 1)), .accept,
                       "a jump that agrees with the fix refused before it is believed")
        XCTAssertEqual(LocationManager.screen(fix(460, age: 0), previous: fix(0, age: 2), now: now, lastRejected: nil), .accept,
                       "a phone on a plane (230 m/s) is followed off a trip")
        XCTAssertEqual(LocationManager.screen(fix(300, age: 0, accuracy: 300), previous: fix(0, age: 1), now: now, lastRejected: nil),
                       .accept, "within the two fixes' own doubt")
    }
}
