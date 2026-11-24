import CoreLocation
import XCTest
@testable import Waypoint

/// The Mapbox lane pick, on the cases the b65 review raised.
final class LaneGuidanceMapboxTests: XCTestCase {
    private let junction = CLLocationCoordinate2D(latitude: 28.4400, longitude: -81.3080)

    private func response(_ intersections: [String]) -> Data {
        Data("""
        {"code":"Ok","matchings":[{"legs":[{"steps":[{"intersections":[\(intersections.joined(separator: ","))]}]}]}]}
        """.utf8)
    }

    func testTargetWithoutLanesDoesNotBorrowNeighbour() throws {
        // The junction itself has no lanes; one ~22 m north does. Not borrowed, and not "no
        // lanes" either (data is right there): inconclusive, so it is never stored as blank.
        let data = response([
            #"{"location":[-81.3080,28.4400]}"#,
            #"{"location":[-81.3080,28.4402],"lanes":[{"valid":true,"indications":["left"]},{"valid":false,"indications":["straight"]}]}"#,
        ])
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: junction)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .inconclusive)
        }
    }

    func testSeparateJunctionBeforeDoesNotLendLanes() throws {
        // Junction A ~22 m before B (the turn), lit for going straight at A; B has none.
        let data = response([
            #"{"location":[-81.3080,28.4398],"lanes":[{"valid":true,"indications":["straight"]},{"valid":true,"indications":["straight","right"]}]}"#,
            #"{"location":[-81.3080,28.4400]}"#,
        ])
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: junction)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .inconclusive)
        }
    }

    func testJunctionWithNoLaneDataAnywhereIsNoLanes() throws {
        let data = response([#"{"location":[-81.3080,28.4400]}"#, #"{"location":[-81.3080,28.4410]}"#])
        XCTAssertNil(try LaneGuidanceService.mapboxRaw(from: data, at: junction))
    }

    func testUnmatchedTraceIsNotMatchedNotNoLanes() {
        let data = Data(#"{"code":"NoMatch","matchings":[]}"#.utf8)
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: junction)) {
            XCTAssertEqual($0 as? LaneGuidanceService.MapboxLaneError, .notMatched)
        }
    }

    func testEntryNodeOfDividedJunctionLendsLanes() throws {
        // The entry node ~11 m before the junction node: one divided junction.
        let data = response([
            #"{"location":[-81.3080,28.4399],"lanes":[{"valid":false,"indications":["straight"]},{"valid":true,"indications":["right"]}]}"#,
            #"{"location":[-81.3080,28.4400]}"#,
        ])
        XCTAssertEqual(try LaneGuidanceService.mapboxRaw(from: data, at: junction), "mapbox:straight|right*")
    }

    func testNoLitLaneIsInconclusive() {
        // Not "no lanes here": it must not be cached as an answer.
        let data = response([
            #"{"location":[-81.3080,28.4400],"lanes":[{"valid":false,"indications":["left"]},{"valid":false,"indications":["straight"]}]}"#,
        ])
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: junction))
    }

    func testAbsentTargetDoesNotTakeNeighbour() {
        // Nothing at the junction; the nearest intersection is ~33 m away with lanes.
        let data = response([
            #"{"location":[-81.3080,28.4403],"lanes":[{"valid":true,"indications":["left"]},{"valid":false,"indications":["straight"]}]}"#,
        ])
        XCTAssertThrowsError(try LaneGuidanceService.mapboxRaw(from: data, at: junction))
    }

    func testActiveLanesPreferredOverValid() throws {
        let data = response([
            #"{"location":[-81.3080,28.4400],"lanes":[{"valid":true,"active":false,"indications":["straight"]},{"valid":true,"active":true,"indications":["straight","right"]}]}"#,
        ])
        let raw = try XCTUnwrap(try LaneGuidanceService.mapboxRaw(from: data, at: junction))
        let lanes = LaneGuidanceService.parseMapbox(raw)
        XCTAssertEqual(lanes.map(\.isRecommended), [false, true])
        XCTAssertEqual(lanes[1].indications, [.through, .right])
    }

    /// Points north from `start`, `step` metres apart (roughly).
    private func line(from start: CLLocationCoordinate2D, count: Int, bearing: Double, step: Double = 20) -> [CLLocationCoordinate2D] {
        (0..<count).map { i in
            let d = Double(i) * step / 111_000
            return CLLocationCoordinate2D(latitude: start.latitude + d * cos(bearing * .pi / 180),
                                          longitude: start.longitude + d * sin(bearing * .pi / 180) / cos(start.latitude * .pi / 180))
        }
    }

    func testPivotPicksTheRightPass() {
        // North straight through the junction, round a block, and back through it heading
        // west to make the turn. With the turn's route index, the westbound pass is used.
        let south = CLLocationCoordinate2D(latitude: 28.4385, longitude: -81.3080)
        let northbound: [CLLocationCoordinate2D] = line(from: south, count: 18, bearing: 0)
        let east: [CLLocationCoordinate2D] = line(from: northbound[17], count: 10, bearing: 90)
        let southbound: [CLLocationCoordinate2D] = line(from: east[9], count: 9, bearing: 180)
        let westStart = southbound[8]
        let west: [CLLocationCoordinate2D] = line(from: westStart, count: 25, bearing: 270)
        let route: [CLLocationCoordinate2D] = northbound + east + southbound + west
        // The westbound point nearest the junction.
        let offset = 18 + 10 + 9
        let westIndex = (offset..<route.count).min { a, b in
            CLLocation(latitude: route[a].latitude, longitude: route[a].longitude)
                .distance(from: CLLocation(latitude: junction.latitude, longitude: junction.longitude))
            < CLLocation(latitude: route[b].latitude, longitude: route[b].longitude)
                .distance(from: CLLocation(latitude: junction.latitude, longitude: junction.longitude))
        }!
        guard let trace = LaneGuidanceService.junctionTrace(route, pivot: westIndex, around: junction) else {
            return XCTFail("no trace")
        }
        XCTAssertEqual(trace.inBearing, 270, accuracy: 20)
    }

    func testForkArmsGetDifferentExitBearings() {
        let approach: [CLLocationCoordinate2D] = line(from: CLLocationCoordinate2D(latitude: 28.4370, longitude: -81.3080), count: 17, bearing: 0)
        let leftArm: [CLLocationCoordinate2D] = Array(line(from: junction, count: 16, bearing: 354).dropFirst())
        let rightArm: [CLLocationCoordinate2D] = Array(line(from: junction, count: 16, bearing: 6).dropFirst())
        let a = LaneGuidanceService.junctionTrace(approach + leftArm, pivot: 16, around: junction)
        let b = LaneGuidanceService.junctionTrace(approach + rightArm, pivot: 16, around: junction)
        XCTAssertNotNil(a); XCTAssertNotNil(b)
        let bucketA = Int((a!.outBearing / 10).rounded()) * 10 % 360
        let bucketB = Int((b!.outBearing / 10).rounded()) * 10 % 360
        XCTAssertNotEqual(bucketA, bucketB)
    }

    @MainActor func testStraightLitForLeftTurnIsDropped() {
        // Lanes borrowed from a node before the junction, lit for going straight.
        let raw = LaneGuidanceService.mapboxPrefix + "left|straight*|straight*"
        XCTAssertTrue(LaneGuidanceService.parse(raw, for: "TURN_LEFT").isEmpty)
        XCTAssertFalse(LaneGuidanceService.parse(raw, for: "STRAIGHT").isEmpty)
    }

    @MainActor func testOnlyLanesForThisTurnStayLit() {
        // Straight lit next to left, for a left turn: the straight lane is not lit here.
        let lanes = LaneGuidanceService.parse(LaneGuidanceService.mapboxPrefix + "left*|straight*|right", for: "TURN_LEFT")
        XCTAssertEqual(lanes.map(\.isRecommended), [true, false, false])
    }

    func testInvalidPivotGivesNoTrace() {
        let route = line(from: CLLocationCoordinate2D(latitude: 28.4370, longitude: -81.3080), count: 40, bearing: 0)
        // Index 2 is ~300 m from the junction: navigation and the geometry disagree.
        XCTAssertNil(LaneGuidanceService.junctionTrace(route, pivot: 2, around: junction))
    }

    @MainActor func testUnlabelledExitKeepsItsLanes() {
        // Apple gives a gentle exit no maneuver; the route bends ~20 degrees right there.
        let approach: [CLLocationCoordinate2D] = line(from: CLLocationCoordinate2D(latitude: 28.4370, longitude: -81.3080), count: 17, bearing: 0)
        let exit: [CLLocationCoordinate2D] = Array(line(from: junction, count: 16, bearing: 20).dropFirst())
        let trace = LaneGuidanceService.junctionTrace(approach + exit, pivot: 16, around: junction)
        let wanted = LaneGuidanceService.effectiveManeuver(nil, trace: trace)
        XCTAssertEqual(wanted, "SLIGHT_RIGHT")
        let lanes = LaneGuidanceService.parse(LaneGuidanceService.mapboxPrefix + "straight|straight|slight right*", for: wanted)
        XCTAssertEqual(lanes.map(\.isRecommended), [false, false, true])
    }

    @MainActor func testKeepTrustsMapboxActiveLanesFromTheVerifiedArm() {
        // A derived KEEP has no side surer than Mapbox's own active lanes, which now come only
        // from the node verified as the route's junction on the route's arm.
        let lanes = LaneGuidanceService.parse(LaneGuidanceService.mapboxPrefix + "slight left*|straight|slight right", for: "KEEP")
        XCTAssertEqual(lanes.map(\.isRecommended), [true, false, false])
        XCTAssertFalse(LaneGuidanceService.parse(LaneGuidanceService.mapboxPrefix + "straight*|straight*|slight right", for: "KEEP").isEmpty)
    }

    func testDenseUTurnDoesNotReenterTheJunction() {
        // North through the junction, U-turn ~100 m on, back south 15 m to the side; a point
        // every 5 m. The trace must not run back past the junction on the return pass.
        let north: [CLLocationCoordinate2D] = line(from: CLLocationCoordinate2D(latitude: junction.latitude - 0.0018, longitude: junction.longitude), count: 61, bearing: 0, step: 5)
        let across: [CLLocationCoordinate2D] = line(from: north.last!, count: 4, bearing: 90, step: 5)
        let south: [CLLocationCoordinate2D] = line(from: across.last!, count: 60, bearing: 180, step: 5)
        let route = north + across + south
        let pivot = route.indices.min { a, b in
            abs(route[a].latitude - junction.latitude) + abs(route[a].longitude - junction.longitude)
            < abs(route[b].latitude - junction.latitude) + abs(route[b].longitude - junction.longitude)
        }!
        let trace = LaneGuidanceService.junctionTrace(route, pivot: pivot, around: junction)
        XCTAssertNotNil(trace)
        // No trace point south of the junction on the return side (east of it).
        let reentered = trace!.path.contains { $0.longitude > junction.longitude + 0.00005 && $0.latitude < junction.latitude + 0.0002 }
        XCTAssertFalse(reentered)
    }

    @MainActor func testOSMWithDerivedManeuverLightsNothing() {
        // OSM's lit lanes would rest on the guessed side alone; those steps take Mapbox only.
        XCTAssertTrue(LaneGuidanceService.parse("through|through|slight_right", for: "KEEP").isEmpty)
        XCTAssertTrue(LaneGuidanceService.parse("through|through|slight_right", for: "SLIGHT_RIGHT").isEmpty)
        XCTAssertTrue(LaneGuidanceService.parse("through|through|merge_to_left", for: "SLIGHT_LEFT").isEmpty)
        // A named turn still uses OSM's table.
        XCTAssertFalse(LaneGuidanceService.parse("left|through|through", for: "TURN_LEFT").isEmpty)
    }

    func testFingerprintFollowsGeometry() {
        let a = line(from: junction, count: 10, bearing: 0)
        var b = a; b[5].latitude += 0.0001
        XCTAssertNotEqual(LaneGuidanceService.fingerprint(a, pivot: 5), LaneGuidanceService.fingerprint(b, pivot: 5))
        XCTAssertNotEqual(LaneGuidanceService.fingerprint(a, pivot: 5), LaneGuidanceService.fingerprint(a, pivot: 6))
    }

    func testFingerprintSeesUnsampledPoints() {
        let a = line(from: junction, count: 21, bearing: 0)
        var b = a; b[7].longitude += 0.00005   // not an end, the middle, or the pivot
        XCTAssertNotEqual(LaneGuidanceService.fingerprint(a, pivot: 5), LaneGuidanceService.fingerprint(b, pivot: 5))
    }

    func testSparseSCurveRampKeepsItsFirstSide() {
        // The ramp leaves right for 40 m, then bends back left; its next vertex is 250 m on,
        // past the bend, so the old next-vertex pick read the side as left.
        let approach: [CLLocationCoordinate2D] = line(from: CLLocationCoordinate2D(latitude: 28.4370, longitude: -81.3080), count: 17, bearing: 0)
        let firstLeg: [CLLocationCoordinate2D] = line(from: junction, count: 2, bearing: 30, step: 40)
        let afterBend: [CLLocationCoordinate2D] = line(from: firstLeg[1], count: 2, bearing: 320, step: 250)
        let route = approach + [firstLeg[1], afterBend[1]]
        let trace = LaneGuidanceService.junctionTrace(route, pivot: 16, around: junction)
        XCTAssertEqual(LaneGuidanceService.effectiveManeuver(nil, trace: trace), "SLIGHT_RIGHT")
    }

    func testShallowParallelForkArmsGetDifferentStoreKeys() {
        // Arms leaving at -3 and +3 degrees, which round to the same bearing buckets.
        let approach: [CLLocationCoordinate2D] = line(from: CLLocationCoordinate2D(latitude: 28.4370, longitude: -81.3080), count: 17, bearing: 0)
        let left: [CLLocationCoordinate2D] = Array(line(from: junction, count: 16, bearing: 357).dropFirst())
        let right: [CLLocationCoordinate2D] = Array(line(from: junction, count: 16, bearing: 3).dropFirst())
        let a = LaneGuidanceService.junctionTrace(approach + left, pivot: 16, around: junction)
        let b = LaneGuidanceService.junctionTrace(approach + right, pivot: 16, around: junction)
        XCTAssertNotEqual(LaneGuidanceService.storeKey(at: junction, bearing: 0, maneuver: nil, trace: a),
                          LaneGuidanceService.storeKey(at: junction, bearing: 0, maneuver: nil, trace: b))
    }

    func testOSMIsNotAskedForDerivedTurns() {
        XCTAssertFalse(LaneGuidanceService.osmCanPaint("KEEP"))
        XCTAssertFalse(LaneGuidanceService.osmCanPaint("SLIGHT_RIGHT"))
        XCTAssertTrue(LaneGuidanceService.osmCanPaint("TURN_LEFT"))
    }

    func testFingerprintIgnoresChangesFarFromTheJunction() {
        var route = line(from: junction, count: 400, bearing: 0, step: 10)   // 4 km
        let before = LaneGuidanceService.fingerprint(route, pivot: 50)
        route[350].longitude += 0.001                                         // 3 km on
        XCTAssertEqual(before, LaneGuidanceService.fingerprint(route, pivot: 50))
        XCTAssertEqual(LaneGuidanceService.fingerprint([], pivot: nil), LaneGuidanceService.fingerprint([], pivot: nil))
    }

    @MainActor func testRampAcceptsSameSideLane() {
        let raw = LaneGuidanceService.mapboxPrefix + "straight|straight|slight right*"
        XCTAssertFalse(LaneGuidanceService.parse(raw, for: "RAMP_RIGHT").isEmpty)
    }

    @MainActor func testStripLitForOtherSideIsDropped() {
        let raw = LaneGuidanceService.mapboxPrefix + "left|straight|right*"
        XCTAssertTrue(LaneGuidanceService.parse(raw, for: "TURN_LEFT").isEmpty)
        XCTAssertFalse(LaneGuidanceService.parse(raw, for: "TURN_RIGHT").isEmpty)
    }

    func testURLHasEndpointOnlyWaypoints() {
        let path = line(from: junction, count: 5, bearing: 0)
        let url = LaneGuidanceService.mapboxURL(for: path, token: "pk.test")!.absoluteString
        XCTAssertTrue(url.contains("waypoints=0;4") || url.contains("waypoints=0%3B4"))
    }
}
