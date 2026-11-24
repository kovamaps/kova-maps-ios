import CoreLocation
import XCTest
@testable import Waypoint

/// Lane guidance is the one piece of navigation UI that can actively send someone into the wrong
/// lane, so the two places it can go wrong — reading OSM's lane syntax, and picking which road at
/// a junction the arrows belong to — are pinned down here rather than left to a test drive.
@MainActor
final class LaneGuidanceTests: XCTestCase {

    // MARK: Parsing OSM's turn:lanes syntax

    func testSplitsLanesAndMarksTheOnesServingTheTurn() {
        let lanes = LaneGuidanceService.parse("left|through|through;right", for: "TURN_RIGHT")

        XCTAssertEqual(lanes.count, 3)
        XCTAssertEqual(lanes.map(\.isRecommended), [false, false, true])
        XCTAssertEqual(lanes[2].indications, [.through, .right])
    }

    func testStraightAheadUsesThroughLanes() {
        let lanes = LaneGuidanceService.parse("left|through|through;right", for: nil)

        XCTAssertEqual(lanes.map(\.isRecommended), [false, true, true])
    }

    func testUnmarkedLaneReadsAsThrough() {
        let lanes = LaneGuidanceService.parse("left||", for: nil)

        XCTAssertEqual(lanes.count, 3)
        XCTAssertEqual(lanes.map(\.isRecommended), [false, true, true])
    }

    func testAPlainLeftLaneAlsoServesASharpLeft() {
        let lanes = LaneGuidanceService.parse("left|through", for: "TURN_SHARP_LEFT")

        XCTAssertEqual(lanes.map(\.isRecommended), [true, false])
    }

    /// A strip with nothing highlighted asks the driver a question instead of answering one, so
    /// paint that doesn't describe this turn is dropped entirely.
    func testDropsLanesWhenNothingServesTheTurn() {
        XCTAssertTrue(LaneGuidanceService.parse("through|through", for: "TURN_LEFT").isEmpty)
    }

    func testIgnoresImplausibleLaneCounts() {
        let tooMany = Array(repeating: "through", count: 14).joined(separator: "|")
        XCTAssertTrue(LaneGuidanceService.parse(tooMany, for: nil).isEmpty)
    }

    // MARK: Picking the road at the junction

    /// A north-south approach and an east-west cross street both sit within metres of the same
    /// junction, and the cross street is just as likely to be tagged. Its arrows on the banner
    /// would be a wrong instruction, not a missing one.
    func testIgnoresTheCrossStreetAtAJunction() {
        let junction = CLLocationCoordinate2D(latitude: 40.7000, longitude: -73.9500)
        let approach = way(
            tags: ["turn:lanes": "left|through", "oneway": "yes"],
            from: CLLocationCoordinate2D(latitude: 40.6980, longitude: -73.9500),
            to: junction
        )
        let crossStreet = way(
            tags: ["turn:lanes": "right|right", "oneway": "yes"],
            from: CLLocationCoordinate2D(latitude: 40.7000, longitude: -73.9520),
            to: junction
        )

        let value = LaneGuidanceService.approachLanes(
            in: [crossStreet, approach], at: junction, travelling: 0  // heading due north
        )

        XCTAssertEqual(value, "left|through")
    }

    /// Two-way street, tagged per direction. OSM's `turn:lanes:forward` apply where the way ends
    /// and `:backward` where it starts, so each direction reads its own set only on the stretch
    /// that leads into the junction.
    func testReadsTheLanesForTheDirectionOfTravel() {
        let junction = CLLocationCoordinate2D(latitude: 40.7000, longitude: -73.9500)
        let tags = ["turn:lanes:forward": "through|right", "turn:lanes:backward": "left|through"]
        // Drawn from the south up to the junction: driving north it ends here (forward lanes).
        let south = way(tags: tags, from: CLLocationCoordinate2D(latitude: 40.6980, longitude: -73.9500), to: junction)
        // Drawn from the junction north: driving south it starts here (backward lanes).
        let north = way(tags: tags, from: junction, to: CLLocationCoordinate2D(latitude: 40.7020, longitude: -73.9500))

        XCTAssertEqual(LaneGuidanceService.approachLanes(in: [north], at: junction, travelling: 180), "left|through")
        XCTAssertEqual(LaneGuidanceService.approachLanes(in: [south], at: junction, travelling: 0), "through|right")
        // Both held: each direction still finds its own approach.
        XCTAssertEqual(LaneGuidanceService.approachLanes(in: [south, north], at: junction, travelling: 180), "left|through")
        XCTAssertEqual(LaneGuidanceService.approachLanes(in: [south, north], at: junction, travelling: 0), "through|right")
        // Leaving the junction on a way: its lanes are for the next junction.
        XCTAssertNil(LaneGuidanceService.approachLanes(in: [north], at: junction, travelling: 0))
    }

    /// A way that passes through the junction and ends 20 m on, at the next one: its
    /// turn:lanes are that junction's, not this one's.
    func testWayEndingAtTheNextJunctionIsNotTheApproach() {
        let junction = CLLocationCoordinate2D(latitude: 40.7000, longitude: -73.9500)
        // A node at this junction, and the way's end at the next, 20 m on.
        let street = way(tags: ["turn:lanes": "left|through", "oneway": "yes"], through: [
            CLLocationCoordinate2D(latitude: 40.6980, longitude: -73.9500), junction,
            CLLocationCoordinate2D(latitude: 40.70018, longitude: -73.9500),
        ])
        XCTAssertNil(LaneGuidanceService.approachLanes(in: [street], at: junction, travelling: 0))
    }

    /// Without a heading there's no way to tell which side of a two-way street's paint applies,
    /// and a backwards lane strip is worse than none.
    func testSkipsATwoWayStreetWithNoHeading() {
        let junction = CLLocationCoordinate2D(latitude: 40.7000, longitude: -73.9500)
        let street = way(
            tags: ["turn:lanes:forward": "through|right", "turn:lanes:backward": "left|through"],
            from: CLLocationCoordinate2D(latitude: 40.6980, longitude: -73.9500),
            to: CLLocationCoordinate2D(latitude: 40.7020, longitude: -73.9500)
        )

        XCTAssertNil(LaneGuidanceService.approachLanes(in: [street], at: junction, travelling: nil))
    }

    // MARK: Maneuver classification

    /// MapKit gives no maneuver type at all, so the turn arrow comes from the shape of the route.
    func testClassifiesTurnsFromRouteGeometry() {
        let corner = CLLocationCoordinate2D(latitude: 40.7000, longitude: -73.9500)
        let fromSouth = [CLLocationCoordinate2D(latitude: 40.6990, longitude: -73.9500), corner]

        let east = [corner, CLLocationCoordinate2D(latitude: 40.7000, longitude: -73.9480)]
        let west = [corner, CLLocationCoordinate2D(latitude: 40.7000, longitude: -73.9520)]
        let onwards = [corner, CLLocationCoordinate2D(latitude: 40.7015, longitude: -73.9500)]
        let back = [corner, CLLocationCoordinate2D(latitude: 40.6985, longitude: -73.9501)]

        XCTAssertEqual(AppleRoutesService.maneuver(approaching: fromSouth, leaving: east), "TURN_RIGHT")
        XCTAssertEqual(AppleRoutesService.maneuver(approaching: fromSouth, leaving: west), "TURN_LEFT")
        // A road that just carries on isn't a maneuver, and Apple shows the straight arrow for it.
        XCTAssertNil(AppleRoutesService.maneuver(approaching: fromSouth, leaving: onwards))
        XCTAssertEqual(AppleRoutesService.maneuver(approaching: fromSouth, leaving: back), "UTURN_LEFT")
    }

    /// A step's polyline is the road leading *up to* its instruction, so the turn it describes is
    /// the angle where that line ends — not where it starts.
    ///
    /// This is the bug that put a right-turn arrow beside "Turn left onto Dean St" on a real
    /// drive: with two turns back to back, reading the angle at the start of a step gives you the
    /// *previous* instruction's turn, and it only shows up when consecutive turns go opposite ways
    /// — a route that turns right twice looks perfectly fine either way.
    func testPairsEachInstructionWithTheTurnAtTheEndOfItsOwnStep() {
        // North up Boerum Pl, left onto Dean St, then right onto Hoyt St.
        let boerum = [
            CLLocationCoordinate2D(latitude: 40.6880, longitude: -73.9900),
            CLLocationCoordinate2D(latitude: 40.6890, longitude: -73.9900),
        ]
        let dean = [
            CLLocationCoordinate2D(latitude: 40.6890, longitude: -73.9900),
            CLLocationCoordinate2D(latitude: 40.6890, longitude: -73.9915),
        ]
        let hoyt = [
            CLLocationCoordinate2D(latitude: 40.6890, longitude: -73.9915),
            CLLocationCoordinate2D(latitude: 40.6900, longitude: -73.9915),
        ]

        // "Turn left onto Dean St" belongs to the Boerum leg, and it is a left.
        XCTAssertEqual(AppleRoutesService.maneuver(approaching: boerum, leaving: dean), "TURN_LEFT")
        // "Turn right onto Hoyt St" belongs to the Dean leg, and it is a right — the reading that
        // pinned it to the start of its own step would have called this one a left.
        XCTAssertEqual(AppleRoutesService.maneuver(approaching: dean, leaving: hoyt), "TURN_RIGHT")
    }

    // MARK: Helpers

    private func way(
        tags: [String: String],
        from: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D
    ) -> LaneGuidanceService.OverpassResponse.Element {
        way(tags: tags, through: [from, to])
    }

    private func way(tags: [String: String], through points: [CLLocationCoordinate2D]) -> LaneGuidanceService.OverpassResponse.Element {
        let geometry = points.map { #"{"lat": \#($0.latitude), "lon": \#($0.longitude)}"# }.joined(separator: ", ")
        let json = """
        {
          "tags": \(jsonObject(tags)),
          "geometry": [\(geometry)]
        }
        """
        // Decoded rather than constructed so the tests exercise the same shape Overpass returns.
        return try! JSONDecoder().decode(
            LaneGuidanceService.OverpassResponse.Element.self, from: Data(json.utf8)
        )
    }

    private func jsonObject(_ tags: [String: String]) -> String {
        let pairs = tags.map { "\"\($0.key)\": \"\($0.value)\"" }.joined(separator: ", ")
        return "{\(pairs)}"
    }
}
