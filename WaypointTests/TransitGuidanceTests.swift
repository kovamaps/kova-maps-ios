import CoreLocation
import MapKit
import XCTest
@testable import Waypoint

/// A transit trip on the map and in its card, over the two-train trip the debug launch draws.
@MainActor
final class TransitGuidanceTests: XCTestCase {
    private let route = DebugTrips.Transit.route()

    // MARK: The card

    private func ride(_ line: String = "L", vehicle: String = "SUBWAY", from: String = "14 St-Union Sq", to: String = "Jefferson St") -> TransitStep {
        TransitStep(lineName: line, lineShortName: line, vehicle: vehicle, departureStop: from, arrivalStop: to, numStops: 9,
                    headsign: "Canarsie-Rockaway Pkwy", color: "#7c858c", departureCoordinate: nil)
    }

    private func guidance(_ leg: TransitGuidance.Leg) -> TransitGuidance {
        TransitGuidance(leg: leg, destinationName: "Home", usesMiles: true)
    }

    func testWalkThenBoardOnceAtTheStop() {
        let walking = guidance(.init(upcoming: ride(), metresLeft: 400, secondsLeft: 290))
        XCTAssertEqual(walking.phase, .walkToStop)
        XCTAssertEqual(walking.title, "Walk to 14 St-Union Sq station")
        XCTAssertEqual(walking.detail?.hasSuffix("about 5 min"), true)
        let there = guidance(.init(upcoming: ride(), metresLeft: 30))
        XCTAssertEqual(there.phase, .board)
        XCTAssertEqual(there.title, "Board the L train")
        XCTAssertEqual(there.detail, "Toward Canarsie-Rockaway Pkwy")
        XCTAssertEqual(guidance(.init(ride: ride(), isBeforeDeparture: true)).phase, .board)
    }

    func testRidingNamesTheExitTheStopsLeftAndTheTransfer() {
        let riding = guidance(.init(ride: ride("Q", to: "14 St-Union Sq"), upcoming: ride(), stopsUntilExit: 3, nextStop: "23 St"))
        XCTAssertEqual(riding.phase, .ride)
        XCTAssertEqual(riding.title, "Exit train at 14 St-Union Sq")
        XCTAssertEqual(riding.detail, "3 stops · Next: 23 St")
        XCTAssertEqual(riding.transfer, "Transfer to the L train")
        XCTAssertEqual(guidance(.init(ride: ride(), stopsUntilExit: 1, nextStop: "Jefferson St")).detail, "Next stop")
        XCTAssertEqual(guidance(.init(ride: route.transitSteps[0])).detail, "Next stop", "one stop is all this ride has")
        let unknown = guidance(.init(ride: ride()))
        XCTAssertNil(unknown.detail, "nothing made up")
        XCTAssertNil(unknown.transfer)
    }

    func testLastWalkAndOtherVehicles() {
        let last = guidance(.init(metresLeft: 200, secondsLeft: 150))
        XCTAssertEqual(last.phase, .walkToDestination)
        XCTAssertEqual(last.title, "Walk to Home")
        let bus = ride("M15", vehicle: "BUS", from: "1 Av/E 42 St", to: "E 14 St")
        XCTAssertEqual(guidance(.init(upcoming: bus, metresLeft: 300)).title, "Walk to 1 Av/E 42 St")
        XCTAssertEqual(guidance(.init(ride: bus)).title, "Exit bus at E 14 St")
        XCTAssertEqual(TransitItinerary.boardTitle(line: "Staten Island Ferry", vehicle: "ferry"), "Board the Staten Island Ferry")
    }

    func testDepartureWording() {
        XCTAssertEqual(TransitItinerary.departures([3, 10, 14, 20]), "Departs in 3, 10, 14 min")
        XCTAssertEqual(TransitItinerary.departures([0, 5]), "Departs now, 5 min")
        XCTAssertEqual(TransitItinerary.departures([0]), "Departs now")
        XCTAssertEqual(TransitItinerary.departures([]), "")
        XCTAssertEqual(TransitItinerary.exitDetail(numStops: 9, stopBefore: "Morgan Av"), "After Morgan Av")
        XCTAssertEqual(TransitItinerary.exitDetail(numStops: 1, stopBefore: nil), "Next stop")
        XCTAssertNil(TransitItinerary.exitDetail(numStops: 9, stopBefore: nil))
        XCTAssertEqual(TransitItinerary.walkDetail(metres: nil, minutes: 4), "About 4 min")
        XCTAssertNil(TransitItinerary.walkDetail(metres: nil, minutes: nil))
    }

    // MARK: The map

    func testLinesStationsAndBadges() {
        let content = TransitRouteContent(route: route, progress: nil, isDark: false)
        XCTAssertEqual(content.lines.filter { $0.color == nil }.count, 3, "to the station, the change, to the door")
        XCTAssertEqual(content.lines.compactMap(\.color).map { $0.uppercased() }, ["F6BC26", "7C858C"], "the MTA's own yellow and grey")
        XCTAssertFalse(content.lines.contains(where: \.isDone))
        XCTAssertEqual(content.badges.count, 2)
        XCTAssertEqual(content.stops.filter { $0.role == .board }.count, 2)
        XCTAssertEqual(content.stops.filter { $0.role == .exit }.count, 2)
        XCTAssertEqual(content.stops.filter { $0.role == .passing }.count, 8, "the L's own stops; the Q's one-stop run has none")
        // The change is named once, with "Q ▸ L" under it.
        XCTAssertEqual(content.stops.filter { !$0.transfer.isEmpty }.map(\.role), [.exit])
        XCTAssertEqual(content.stops.filter { TransitRouteContent.sameName($0.name, "14 St-Union Sq") }.count, 1)
        XCTAssertNotNil(TransitBadge.image(named: content.stops.first { !$0.transfer.isEmpty }?.transfer ?? ""))
    }

    func testProgressFadesWhatIsBehind() {
        let ride = DebugTrips.Transit.legRange(3, of: route)
        let content = TransitRouteContent(route: route, progress: ride.lowerBound + ride.count / 2, isDark: true)
        XCTAssertEqual(content.lines.filter { $0.color != nil && $0.isDone }.count, 2, "the Q and the first half of the L")
        XCTAssertEqual(content.lines.filter { $0.color != nil && !$0.isDone }.count, 1)
        let passing = content.stops.filter { $0.role == .passing }
        XCTAssertTrue(passing.contains(where: \.isDone))
        XCTAssertTrue(passing.contains { !$0.isDone })
        XCTAssertEqual(content.stops.last { $0.role == .exit }?.isDone, false)
    }

    func testKeyAndCacheRedrawOnlyWhenSomethingMoves() {
        let cache = TransitRouteContentCache()
        // The very same arrays, not equal ones worked out again.
        func storage(_ content: TransitRouteContent) -> [UnsafeRawPointer?] {
            [content.lines.withUnsafeBytes(\.baseAddress), content.stops.withUnsafeBytes(\.baseAddress)]
        }
        let first = cache.content(for: route, progress: 3, isDark: false), again = cache.content(for: route, progress: 3, isDark: false)
        XCTAssertEqual(storage(first), storage(again))
        XCTAssertNotEqual(storage(first), storage(TransitRouteContent(route: route, progress: 3, isDark: false)))
        XCTAssertNotEqual(cache.content(for: route, progress: 3, isDark: false), cache.content(for: route, progress: 4, isDark: false))
        XCTAssertNotEqual(cache.content(for: route, progress: 3, isDark: false), cache.content(for: route, progress: 3, isDark: true))
        XCTAssertTrue(cache.content(for: nil, progress: nil, isDark: false).isEmpty)
    }

    func testColoursThatWouldVanishAreReplaced() {
        XCTAssertNotEqual(TransitRouteContent.drawn("000000", isDark: true), "000000")
        XCTAssertEqual(TransitRouteContent.drawn("000000", isDark: false), "000000")
        XCTAssertNotEqual(TransitRouteContent.drawn("FFFFFF", isDark: false), "FFFFFF")
        XCTAssertEqual(TransitRouteContent.drawn("FCCC0A", isDark: false), "FCCC0A")
    }

    func testLayersAreValidAndNamedOnce() {
        for isDark in [false, true] {
            let layers = MapboxTransitRouteLayers.layers(isDark: isDark)
            let ids = layers.compactMap { $0["id"] as? String }
            XCTAssertEqual(ids.count, layers.count)
            XCTAssertEqual(Set(ids).count, ids.count)
            XCTAssertTrue(layers.allSatisfy(JSONSerialization.isValidJSONObject))
            // Lines and beads under the dot's slot; names and badges above the style's own names.
            XCTAssertTrue(layers.allSatisfy { ($0["type"] as? String == "symbol") == ($0["slot"] == nil) })
        }
    }

    func testAnExpressIsNotGivenTheStopsItSkips() {
        func dots(_ stops: Int?) -> [TransitStationDot] {
            let step = TransitStep(lineName: "J", lineShortName: "J", vehicle: "SUBWAY", departureStop: "Flushing Av", arrivalStop: "Fulton St",
                                   numStops: stops, headsign: nil, color: nil,
                                   departureCoordinate: CLLocationCoordinate2D(latitude: 40.7003, longitude: -73.9411))
            return TransitStationDotBuilder.dots(steps: [step], segments: [], fallbackStops: [])
        }
        let every = dots(nil)
        XCTAssertGreaterThan(every.count, 5)
        XCTAssertEqual(dots(every.count - 1).count, every.count)
        XCTAssertEqual(dots(2).map(\.role), [.board, .exit], "a different count: only the ends are certain")
    }

    // MARK: The path and the camera

    func testPathMeasuresFindsAndSplits() {
        let path = TransitPath([0, 0.001, 0.002].map { CLLocationCoordinate2D(latitude: 40.7 + $0, longitude: -73.9) })
        XCTAssertEqual(path.length, 222.4, accuracy: 0.5)
        let near = path.nearest(to: .init(latitude: 40.7005, longitude: -73.8999))
        XCTAssertEqual(near?.along ?? 0, 55.6, accuracy: 0.5)
        XCTAssertEqual(near?.offset ?? 0, 8.4, accuracy: 0.5)
        let (done, ahead) = path.split(at: 55.6)
        XCTAssertEqual(done.count, 2)
        XCTAssertEqual(ahead.count, 3)
        XCTAssertEqual(done.last?.latitude, ahead.first?.latitude)
        XCTAssertNil(TransitPath([]).nearest(to: path.points[0]))
        XCTAssertEqual(TransitPath([path.points[0]]).length, 0)
    }

    func testFramingHoldsTheRestOfTheLegAndMovesOnlyWhenItMust() throws {
        let here = CLLocationCoordinate2D(latitude: 40.7, longitude: -73.9), stop = CLLocationCoordinate2D(latitude: 40.71, longitude: -73.9)
        let whole = try XCTUnwrap(TransitLegFraming.rect(ahead: [stop], from: here))
        for end in [here, stop] { XCTAssertTrue(whole.insetBy(dx: -1, dy: -1).contains(MKMapPoint(end))) }
        XCTAssertTrue(TransitLegFraming.needsFit(from: nil, to: whole))
        let little = try XCTUnwrap(TransitLegFraming.rect(ahead: [stop], from: .init(latitude: 40.701, longitude: -73.9)))
        XCTAssertFalse(TransitLegFraming.needsFit(from: whole, to: little))
        let half = try XCTUnwrap(TransitLegFraming.rect(ahead: [stop], from: .init(latitude: 40.705, longitude: -73.9)))
        XCTAssertTrue(TransitLegFraming.needsFit(from: whole, to: half))
        let elsewhere = try XCTUnwrap(TransitLegFraming.rect(ahead: [stop], from: .init(latitude: 40.69, longitude: -73.9)))
        XCTAssertTrue(TransitLegFraming.needsFit(from: whole, to: elsewhere))
        // A stop at the edge has room beside it for its name.
        let east = CLLocationCoordinate2D(latitude: 40.7, longitude: -73.88)
        let across = try XCTUnwrap(TransitLegFraming.rect(ahead: [east], from: here))
        XCTAssertGreaterThan((across.maxX - MKMapPoint(east).x) / across.width, 0.1)
        // At the stop itself: the corner, not a paving stone.
        let corner = try XCTUnwrap(TransitLegFraming.rect(ahead: [stop], from: stop))
        XCTAssertEqual(corner.width / MKMapPointsPerMeterAtLatitude(40.71), TransitLegFraming.smallestMetres, accuracy: 1)
        XCTAssertNil(TransitLegFraming.rect(ahead: [], from: nil))
    }
}
