import CoreLocation
import XCTest
@testable import Waypoint

final class TransitNetworkTests: XCTestCase {
    func testDecodesRowsAsTheDatabaseSendsThem() throws {
        let stops = try JSONDecoder().decode([TransitStop].self, from: Data("""
        [{"agency":"sunrail","agency_name":"SunRail","stop_id":"7","name":"Church Street",
          "latitude":28.5399,"longitude":-81.3806,"mode":"rail","routes":["SunRail"]}]
        """.utf8))
        XCTAssertEqual(stops.first?.id, "sunrail:7")
        XCTAssertEqual(stops.first?.symbol, "train.side.front.car")
        XCTAssertFalse(stops[0].isBus)

        let lines = try JSONDecoder().decode([TransitLine].self, from: Data("""
        [{"agency":"sunrail","line_id":"SR:0","name":"SunRail","color":null,"mode":"rail",
          "path":[[-81.38,28.54],[-81.37,28.60],[5]]}]
        """.utf8))
        XCTAssertEqual(lines[0].coordinates.count, 2)
        XCTAssertEqual(lines[0].coordinates[0].latitude, 28.54)
    }

    func testCellsTileTheMapAndNegativeLongitudesRoundDown() {
        let orlando = CLLocationCoordinate2D(latitude: 28.5383, longitude: -81.3792)
        let rail = TransitNetwork.Cell(orlando, size: TransitNetwork.railCellSize)
        XCTAssertEqual(rail.south, 28)
        XCTAssertEqual(rail.west, -82)
        XCTAssertEqual(rail.north, 29)
        XCTAssertEqual(rail.east, -81)
        let bus = TransitNetwork.Cell(orlando, size: TransitNetwork.busCellSize)
        XCTAssertLessThanOrEqual(bus.south, orlando.latitude)
        XCTAssertGreaterThan(bus.north, orlando.latitude)
        XCTAssertLessThanOrEqual(bus.west, orlando.longitude)
        XCTAssertGreaterThan(bus.east, orlando.longitude)
    }

    func testQueriesAskForOneSquareAndTheRightKind() {
        let cell = TransitNetwork.Cell(CLLocationCoordinate2D(latitude: 28.5, longitude: -81.4), size: 1)
        let rail = TransitNetwork.stopsQuery(in: cell, buses: false)
        XCTAssertTrue(rail.contains(URLQueryItem(name: "mode", value: "neq.bus")))
        XCTAssertTrue(rail.contains(URLQueryItem(name: "latitude", value: "gte.28.0")))
        XCTAssertTrue(rail.contains(URLQueryItem(name: "longitude", value: "lt.-81.0")))
        XCTAssertTrue(TransitNetwork.stopsQuery(in: cell, buses: true).contains(URLQueryItem(name: "mode", value: "eq.bus")))
        let lines = TransitNetwork.linesQuery(in: cell)
        XCTAssertTrue(lines.contains(URLQueryItem(name: "south", value: "lte.29.0")))
        XCTAssertTrue(lines.contains(URLQueryItem(name: "east", value: "gte.-82.0")))
    }

    func testNearestKeepsTheClosestFewInReach() {
        func stop(_ id: String, _ lat: Double) -> TransitStop {
            TransitStop(agency: "a", agencyName: "A", stopID: id, name: id, latitude: lat, longitude: -81, mode: "bus", routes: [])
        }
        let center = CLLocationCoordinate2D(latitude: 28, longitude: -81)
        let picked = TransitNetwork.nearest([stop("far", 28.5), stop("near", 28.001), stop("mid", 28.004)],
                                            to: center, within: 1_000, limit: 5)
        XCTAssertEqual(picked.map(\.stopID), ["near", "mid"])
        XCTAssertEqual(TransitNetwork.nearest([stop("a", 28.001), stop("b", 28.002)], to: center, within: 1_000, limit: 1).count, 1)
    }
}
