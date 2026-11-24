import CoreLocation
import MapKit
import XCTest
@testable import Waypoint

/// The gaps a drive found: no lanes at a motorway exit or a fork, where MapKit's route bends too
/// little to name a turn, and paint split across ways or sitting at a gore a few metres off the
/// route's corner. All geometry here is made up, laid out in metres from one point.
@MainActor
final class LaneCoverageTests: XCTestCase {
    private let origin = CLLocationCoordinate2D(latitude: 40.30, longitude: -74.20)

    /// Metres east and north of `origin`.
    private func at(_ east: Double, _ north: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: origin.latitude + north / 111_320,
                               longitude: origin.longitude + east / (111_320 * cos(origin.latitude * .pi / 180)))
    }

    private func way(_ tags: [String: String], _ points: [(Double, Double)]) -> LaneGuidanceService.OverpassResponse.Element {
        .init(tags: tags, geometry: points.map { let c = at($0.0, $0.1); return .init(lat: c.latitude, lon: c.longitude) })
    }

    private let exitArm: [(Double, Double)] = [(0, 0), (2, 20), (6, 40), (12, 60), (20, 80), (30, 100), (45, 140), (60, 180), (75, 220), (90, 260), (105, 300)]

    /// The road north to the junction, a point every 20 m.
    private var approachRoute: [CLLocationCoordinate2D] { stride(from: -300.0, to: 0, by: 20).map { at(0, $0) } }

    private func junction(takingTheExit: Bool) throws -> LaneGuidanceService.Junction {
        let after = takingTheExit ? exitArm.map { at($0.0, $0.1) } : stride(from: 0.0, through: 400, by: 20).map { at(0, $0) }
        let route = approachRoute + after
        return try XCTUnwrap(LaneGuidanceService.junction(route: route, pivot: approachRoute.count, at: at(0, 0),
                                                          maneuver: nil, bearing: nil))
    }

    /// The gore: motorway in with the exit lane painted, the motorway on and the ramp off.
    private func diverge(approachTags: [String: String] = ["highway": "motorway", "oneway": "yes", "turn:lanes": "none|none|slight_right"],
                         withArms: Bool = true) -> [LaneGuidanceService.OverpassResponse.Element] {
        var ways = [way(approachTags, [(0, -400), (0, -200), (0, 0)])]
        if withArms {
            ways.append(way(["highway": "motorway", "oneway": "yes"], [(0, 0), (0, 200), (0, 400)]))
            ways.append(way(["highway": "motorway_link", "oneway": "yes"], exitArm))
        }
        return ways
    }

    // MARK: Exits and forks Apple names nothing at

    func testAnUnnamedExitIsWorkedOutAsASlightTurnThatOSMAloneCouldNotPaintBefore() throws {
        let junction = try junction(takingTheExit: true)
        XCTAssertEqual(junction.maneuver, "SLIGHT_RIGHT")
        XCTAssertFalse(LaneGuidanceService.osmCanPaint(junction.maneuver))
    }

    func testTakingTheExitLightsTheExitLane() throws {
        let junction = try junction(takingTheExit: true)
        let raw = try XCTUnwrap(LaneGuidanceService.osmRow(in: diverge(), for: junction))
        XCTAssertEqual(raw, "osmfork:R:none|none|slight_right")
        let lanes = LaneGuidanceService.parse(raw, for: junction.maneuver, bend: junction.bend)
        XCTAssertEqual(lanes.map(\.isRecommended), [false, false, true])
    }

    func testStayingOnTheMotorwayLightsTheLanesThatCarryOn() throws {
        let junction = try junction(takingTheExit: false)
        XCTAssertEqual(junction.maneuver, "KEEP")
        let raw = try XCTUnwrap(LaneGuidanceService.osmRow(in: diverge(), for: junction))
        XCTAssertEqual(LaneGuidanceService.parse(raw, for: junction.maneuver).map(\.isRecommended), [true, true, false])
    }

    func testAThroughLaneSharedWithTheExitIsLitBothWays() throws {
        let tags = ["highway": "motorway", "oneway": "yes", "turn:lanes": "through|through|through;slight_right"]
        let exit = try XCTUnwrap(LaneGuidanceService.osmRow(in: diverge(approachTags: tags), for: try junction(takingTheExit: true)))
        XCTAssertEqual(LaneGuidanceService.parse(exit, for: nil).map(\.isRecommended), [false, false, true])
        let stay = try XCTUnwrap(LaneGuidanceService.osmRow(in: diverge(approachTags: tags), for: junction(takingTheExit: false)))
        XCTAssertEqual(LaneGuidanceService.parse(stay, for: nil).map(\.isRecommended), [true, true, true])
    }

    /// A lane tile holds only lane-tagged ways, so the arms are not there to show a fork: no
    /// row from it (Overpass, which fetches the main roads too, is asked instead).
    func testNoForkInTheDataMeansNoRowForAnUnnamedStep() throws {
        XCTAssertNil(LaneGuidanceService.osmRow(in: diverge(withArms: false), for: try junction(takingTheExit: true)))
    }

    /// A main road curving right past an exit-only lane, the case that kept OSM off unnamed
    /// steps: the route stays on the one road ahead, so there is no fork to take a side of.
    func testACurvingRoadWithOneWayOnHasNoSide() throws {
        let curve = exitArm.map { at($0.0, $0.1) }
        let route = approachRoute + curve
        let junction = try XCTUnwrap(LaneGuidanceService.junction(route: route, pivot: approachRoute.count, at: at(0, 0),
                                                                  maneuver: nil, bearing: nil))
        let ways = [diverge(withArms: false)[0], way(["highway": "motorway", "oneway": "yes"], exitArm)]
        XCTAssertNil(LaneGuidanceService.forkSide(in: ways, at: junction.coordinate, trace: junction.trace))
        XCTAssertNil(LaneGuidanceService.osmRow(in: ways, for: junction))
    }

    func testAThreeWaySplitWithTheRouteInTheMiddleHasNoSide() throws {
        let junction = try junction(takingTheExit: false)
        let ways = diverge() + [way(["highway": "motorway_link", "oneway": "yes"], exitArm.map { (-$0.0, $0.1) })]
        XCTAssertNil(LaneGuidanceService.forkSide(in: ways, at: junction.coordinate, trace: junction.trace))
    }

    func testForkPaintThatPointsNeitherWaySaysNothing() {
        XCTAssertTrue(LaneGuidanceService.parse("osmfork:R:through|through", for: nil).isEmpty)
        XCTAssertTrue(LaneGuidanceService.parse("osmfork:X:slight_right|through", for: nil).isEmpty)
        XCTAssertEqual(LaneGuidanceService.parse("osmfork:L:slight_left|slight_left|slight_right", for: nil).map(\.isRecommended),
                       [true, true, false])
    }

    /// A worked-out step's stored answer is keyed apart from before, so a month-old Mapbox "no
    /// lanes" (from when OSM was never asked about it) does not stand.
    func testUnnamedStepsGetTheirOwnStoreKey() throws {
        let junction = try junction(takingTheExit: true)
        XCTAssertTrue(junction.cacheKey.hasSuffix("|SLIGHT_RIGHT|fork"))
        let named = LaneGuidanceService.storeKey(at: junction.coordinate, bearing: nil, maneuver: "TURN_RIGHT", trace: junction.trace)
        XCTAssertTrue(named.hasSuffix("|TURN_RIGHT"))
    }

    // MARK: Finding the approach

    /// Paint split at a bridge: a 20 m stub into the junction, with the same tags as the way
    /// before it, used to fail the 30 m length check on its own.
    func testPaintSplitAcrossWaysIsJoined() {
        let tags = ["highway": "primary", "oneway": "yes", "turn:lanes": "left|through|right"]
        let ways = [way(tags, [(0, -300), (0, -20)]), way(tags, [(0, -20), (0, 0)])]
        XCTAssertEqual(LaneGuidanceService.approachLanes(in: ways, at: at(0, 0), travelling: 0, approach: [at(0, -40), at(0, -20), at(0, 0)]),
                       "left|through|right")
    }

    /// A median link (other tags) is never joined onto: still not the approach.
    func testAShortWayIsNotJoinedToAnotherRoad() {
        let ways = [way(["highway": "primary", "oneway": "yes", "turn:lanes": "through|through"], [(0, -300), (0, -20)]),
                    way(["highway": "primary", "oneway": "yes", "turn:lanes": "left|left"], [(0, -20), (0, 0)])]
        XCTAssertNil(LaneGuidanceService.approachLanes(in: ways, at: at(0, 0), travelling: 0))
    }

    /// At motorway scale the diverge node can sit 15 m from the route's corner.
    func testAMotorwayGoreAFewMetresOffStillMatches() {
        let motorway = way(["highway": "motorway", "oneway": "yes", "turn:lanes": "none|slight_right"], [(0, -300), (0, -15)])
        XCTAssertEqual(LaneGuidanceService.approachLanes(in: [motorway], at: at(0, 0), travelling: 0), "none|slight_right")
        let street = way(["highway": "primary", "oneway": "yes", "turn:lanes": "none|right"], [(0, -300), (0, -15)])
        XCTAssertNil(LaneGuidanceService.approachLanes(in: [street], at: at(0, 0), travelling: 0))
    }

    // MARK: The car's strip

    func testTheCarShowsUpToTwelveLanes() {
        func lanes(_ n: Int) -> [LaneGuidanceService.Lane] {
            (0..<n).map { .init(id: $0, indications: [.through, .right], isRecommended: $0 == n - 1) }
        }
        XCTAssertNotNil(CarLaneStrip.image(for: lanes(10)))
        XCTAssertNil(CarLaneStrip.image(for: lanes(13)))
        XCTAssertEqual(CarLaneStrip.symbols(for: lanes(10)[0], laneCount: 10), [.through])
        XCTAssertEqual(CarLaneStrip.symbols(for: lanes(4)[0], laneCount: 4), [.through, .right])
    }
}
