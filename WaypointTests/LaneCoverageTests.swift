import CoreLocation
import CarPlay
import MapKit
import XCTest
@testable import Waypoint

/// The gaps a drive found: no lanes at a motorway exit or a fork, where MapKit's route bends too
/// little to name a turn, and paint split across ways or sitting at a gore a few metres off the
/// route's corner. All geometry here is made up, laid out in metres from one point.
@MainActor
final class LaneCoverageTests: XCTestCase {
    private let origin = CLLocationCoordinate2D(latitude: 40.30, longitude: -74.20)

    /// The whole layout turned by this many degrees clockwise: heading north at 0.
    private var heading = 0.0
    /// The layout mirrored left for right (an exit on the left).
    private var mirrored = false

    /// Metres right of and ahead of `origin`, on the layout's heading.
    private func at(_ right: Double, _ ahead: Double) -> CLLocationCoordinate2D {
        let r = (mirrored ? -right : right), angle = heading * .pi / 180
        let east = r * cos(angle) + ahead * sin(angle)
        let north = -r * sin(angle) + ahead * cos(angle)
        return CLLocationCoordinate2D(latitude: origin.latitude + north / 111_320,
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
        let raw = try XCTUnwrap(LaneGuidanceService.osmRow(in: diverge(), for: junction, allRoads: true))
        XCTAssertEqual(raw, "osmfork:R:none|none|slight_right")
        let lanes = LaneGuidanceService.parse(raw, for: junction.maneuver, bend: junction.bend)
        XCTAssertEqual(lanes.map(\.isRecommended), [false, false, true])
    }

    func testStayingOnTheMotorwayLightsTheLanesThatCarryOn() throws {
        let junction = try junction(takingTheExit: false)
        XCTAssertEqual(junction.maneuver, "KEEP")
        let raw = try XCTUnwrap(LaneGuidanceService.osmRow(in: diverge(), for: junction, allRoads: true))
        XCTAssertEqual(LaneGuidanceService.parse(raw, for: junction.maneuver).map(\.isRecommended), [true, true, false])
    }

    func testAThroughLaneSharedWithTheExitIsLitBothWays() throws {
        let tags = ["highway": "motorway", "oneway": "yes", "turn:lanes": "through|through|through;slight_right"]
        let exit = try XCTUnwrap(LaneGuidanceService.osmRow(in: diverge(approachTags: tags), for: try junction(takingTheExit: true), allRoads: true))
        XCTAssertEqual(LaneGuidanceService.parse(exit, for: nil).map(\.isRecommended), [false, false, true])
        let stay = try XCTUnwrap(LaneGuidanceService.osmRow(in: diverge(approachTags: tags), for: try junction(takingTheExit: false), allRoads: true))
        XCTAssertEqual(LaneGuidanceService.parse(stay, for: nil).map(\.isRecommended), [true, true, true])
    }

    /// A lane tile holds only lane-tagged ways, so the arms are not there to show a fork: no
    /// row from it (Overpass, which fetches the main roads too, is asked instead).
    func testNoForkInTheDataMeansNoRowForAnUnnamedStep() throws {
        XCTAssertNil(LaneGuidanceService.osmRow(in: diverge(withArms: false), for: try junction(takingTheExit: true), allRoads: true))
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
        XCTAssertNil(LaneGuidanceService.osmRow(in: ways, for: junction, allRoads: true))
    }

    /// The same exit driven east-north-east, south-west, and as a left exit.
    func testTheSideHoldsOnAnyHeadingAndForALeftExit() throws {
        for (turn, mirror, expected) in [(67.0, false, "R"), (225.0, false, "R"), (0.0, true, "L"), (135.0, true, "L")] {
            heading = turn; mirrored = mirror
            let tags = ["highway": "motorway", "oneway": "yes", "turn:lanes": mirror ? "slight_left|none|none" : "none|none|slight_right"]
            let exit = try XCTUnwrap(LaneGuidanceService.osmRow(in: diverge(approachTags: tags), for: try junction(takingTheExit: true), allRoads: true),
                                     "heading \(turn)")
            XCTAssertEqual(exit, "osmfork:\(expected):" + tags["turn:lanes"]!, "heading \(turn)")
            XCTAssertEqual(LaneGuidanceService.parse(exit, for: nil).map(\.isRecommended),
                           mirror ? [true, false, false] : [false, false, true], "heading \(turn)")
            let stay = try XCTUnwrap(LaneGuidanceService.osmRow(in: diverge(approachTags: tags), for: try junction(takingTheExit: false), allRoads: true))
            XCTAssertEqual(LaneGuidanceService.parse(stay, for: nil).map(\.isRecommended),
                           mirror ? [false, true, true] : [true, true, false], "heading \(turn)")
        }
    }

    /// A lane tile's ways alone never show a fork, even with the arms tagged: a road it leaves
    /// out could be a third arm.
    func testATileNeverAnswersAnUnnamedStep() throws {
        XCTAssertNil(LaneGuidanceService.osmRow(in: diverge(), for: try junction(takingTheExit: true), allRoads: false))
    }

    /// Arms only a lane apart where they are measured: Apple's line a few metres off could be
    /// on either, so no side.
    func testArmsTooCloseToTellApartHaveNoSide() throws {
        let tight: [(Double, Double)] = [(0, 0), (1, 30), (3, 60), (5, 90), (6, 120), (7, 160), (8, 220), (9, 300)]
        let route = approachRoute + tight.map { at($0.0, $0.1) }
        let junction = try XCTUnwrap(LaneGuidanceService.junction(route: route, pivot: approachRoute.count, at: at(0, 0),
                                                                  maneuver: nil, bearing: nil))
        let ways = [diverge(withArms: false)[0],
                    way(["highway": "motorway", "oneway": "yes"], [(0, 0), (0, 200), (0, 400)]),
                    way(["highway": "motorway_link", "oneway": "yes"], tight)]
        XCTAssertNil(LaneGuidanceService.forkSide(in: ways, at: junction.coordinate, trace: junction.trace))
    }

    /// The arms agree at 60 m but the route is on the other side of them by 120 m (an arm
    /// that crosses over): no side.
    func testArmsThatDisagreeFurtherOnHaveNoSide() throws {
        let crossing: [(Double, Double)] = [(0, 0), (6, 30), (12, 60), (0, 90), (-20, 120), (-40, 160), (-60, 220)]
        let route = approachRoute + crossing.map { at($0.0, $0.1) }
        let junction = try XCTUnwrap(LaneGuidanceService.junction(route: route, pivot: approachRoute.count, at: at(0, 0),
                                                                  maneuver: nil, bearing: nil))
        let ways = [diverge(withArms: false)[0],
                    way(["highway": "motorway", "oneway": "yes"], [(0, 0), (0, 200), (0, 400)]),
                    way(["highway": "motorway_link", "oneway": "yes"], crossing)]
        XCTAssertNil(LaneGuidanceService.forkSide(in: ways, at: junction.coordinate, trace: junction.trace))
    }

    /// OSM splits the motorway 30 m past the gore: the short piece is carried on into the next
    /// way, and the exit still has its side.
    func testAMotorwaySplitJustPastTheGoreIsCarriedOn() throws {
        let ways = [diverge(withArms: false)[0],
                    way(["highway": "motorway", "oneway": "yes"], [(0, 0), (0, 30)]),
                    way(["highway": "motorway", "oneway": "yes"], [(0, 30), (0, 400)]),
                    way(["highway": "motorway_link", "oneway": "yes"], exitArm)]
        XCTAssertEqual(try LaneGuidanceService.osmRow(in: ways, for: junction(takingTheExit: true), allRoads: true),
                       "osmfork:R:none|none|slight_right")
    }

    /// Three arms, the route in the middle, the right one split 30 m on: carried on, it is
    /// still a third arm, so still no side.
    func testAThreeWaySplitWithAShortRightArmStillHasNoSide() throws {
        let junction = try junction(takingTheExit: false)
        let right = exitArm
        let ways = [diverge(withArms: false)[0],
                    way(["highway": "motorway", "oneway": "yes"], [(0, 0), (0, 400)]),
                    way(["highway": "motorway_link", "oneway": "yes"], Array(right.prefix(3))),
                    way(["highway": "motorway_link", "oneway": "yes"], Array(right.dropFirst(2))),
                    way(["highway": "motorway_link", "oneway": "yes"], exitArm.map { (-$0.0, $0.1) })]
        XCTAssertNil(LaneGuidanceService.forkSide(in: ways, at: junction.coordinate, trace: junction.trace))
    }

    /// An arm that ends 40 m on with nothing after it in the data cannot be placed: no side,
    /// rather than a side worked out without it.
    func testAnArmEndingShortWithNothingAfterItMeansNoSide() throws {
        let junction = try junction(takingTheExit: false)
        let ways = diverge() + [way(["highway": "motorway_link", "oneway": "yes"], [(0, 0), (-4, 20), (-10, 40)])]
        XCTAssertNil(LaneGuidanceService.forkSide(in: ways, at: junction.coordinate, trace: junction.trace))
    }

    /// The route's own arm ends between 60 and 120 m in the data while the other reaches it:
    /// the 120 m check cannot be made, so no side.
    func testTheRoutesArmEndingBefore120mGivesNoSide() throws {
        let ways = [diverge(withArms: false)[0],
                    way(["highway": "motorway", "oneway": "yes"], [(0, 0), (0, 400)]),
                    way(["highway": "motorway_link", "oneway": "yes"], Array(exitArm.prefix(6)))]
        let junction = try junction(takingTheExit: true)
        XCTAssertNil(LaneGuidanceService.forkSide(in: ways, at: junction.coordinate, trace: junction.trace))
    }

    /// The ramp splits again 100 m on: the straighter way on is followed, and the side holds.
    func testAnArmThatSplitsAgainFollowsTheStraighterWay() throws {
        let ways = [diverge(withArms: false)[0],
                    way(["highway": "motorway", "oneway": "yes"], [(0, 0), (0, 400)]),
                    way(["highway": "motorway_link", "oneway": "yes"], Array(exitArm.prefix(6))),
                    way(["highway": "motorway_link", "oneway": "yes"], [(30, 100), (90, 110), (150, 110)]),
                    way(["highway": "motorway_link", "oneway": "yes"], Array(exitArm.dropFirst(5)))]
        let junction = try junction(takingTheExit: true)
        XCTAssertEqual(LaneGuidanceService.forkSide(in: ways, at: junction.coordinate, trace: junction.trace), .right)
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

    /// A one-way drawn away from where the stub starts leaves that node: another road, even with
    /// the same tags, never the stub's earlier part.
    func testAOneWayLeavingTheJoinIsNotJoined() {
        let tags = ["highway": "primary", "oneway": "yes", "turn:lanes": "left|through|right"]
        let ways = [way(tags, [(0, -20), (0, -300)]), way(tags, [(0, -20), (0, 0)])]
        XCTAssertNil(LaneGuidanceService.approachLanes(in: ways, at: at(0, 0), travelling: 0))
    }

    /// A two-way road's `:forward` lanes on a piece drawn the other way are the other
    /// direction's: not joined. Drawn the same way, it is.
    func testATwoWayEarlierPartIsJoinedOnlyWhenDrawnTheSameWay() {
        let tags = ["highway": "primary", "turn:lanes:forward": "left|through"]
        let stub = way(tags, [(0, -20), (0, 0)])
        XCTAssertNil(LaneGuidanceService.approachLanes(in: [way(tags, [(0, -20), (0, -300)]), stub], at: at(0, 0), travelling: 0))
        XCTAssertEqual(LaneGuidanceService.approachLanes(in: [way(tags, [(0, -300), (0, -20)]), stub], at: at(0, 0), travelling: 0),
                       "left|through")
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

    /// The wider reach is short of the corner only: a motorway way ending 15 m past it is the
    /// stretch beyond, with the next junction's paint.
    func testAMotorwayWayEndingPastTheCornerIsNotTheApproach() {
        let beyond = way(["highway": "motorway", "oneway": "yes", "turn:lanes": "none|slight_right"], [(0, -300), (0, 15)])
        XCTAssertNil(LaneGuidanceService.approachLanes(in: [beyond], at: at(0, 0), travelling: 0))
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

    /// The cluster and head-up display get the same lanes as data, with the shared movement lit.
    func testTheCarSendsLaneGuidanceForTheCluster() throws {
        let lanes: [LaneGuidanceService.Lane] = [
            .init(id: 0, indications: [.left], isRecommended: false),
            .init(id: 1, indications: [.through], isRecommended: false),
            .init(id: 2, indications: [.through, .right], isRecommended: true),
            .init(id: 3, indications: [.right], isRecommended: true),
        ]
        let guidance = try XCTUnwrap(CarLaneStrip.guidance(for: lanes))
        XCTAssertEqual(guidance.lanes.count, 4)
        XCTAssertEqual(guidance.lanes[0].status, .notGood)
        XCTAssertEqual(guidance.lanes[2].status, .preferred)
        XCTAssertEqual(guidance.lanes[2].highlightedAngle?.value, 90)
        XCTAssertEqual(guidance.lanes[2].angles.map(\.value), [0])
        XCTAssertFalse(guidance.instructionVariants.isEmpty)
        XCTAssertNil(CarLaneStrip.guidance(for: Array(lanes.prefix(1))))
    }
}
