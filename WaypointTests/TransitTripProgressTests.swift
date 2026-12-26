import CoreLocation
import MapKit
import XCTest
@testable import Waypoint

/// A transit trip as Google sends it, one step per walking instruction, driven through
/// `NavigationViewModel` by location updates. A step's end is not the station: the card used to
/// say "Board" at the first corner.
@MainActor
final class TransitTripProgressTests: XCTestCase {
    private let start = CLLocationCoordinate2D(latitude: 41.8800, longitude: -87.6300)
    private var now = Date(timeIntervalSinceReferenceDate: 830_000_000)

    // MARK: The trip

    private struct Step {
        var metres: Double, bearing: Double, seconds: Int
        var ride: (line: String, from: String, to: String)?
    }

    /// 600 m on foot in three instructions, the Red Line, a 250 m change in two, the Blue Line,
    /// and 400 m in three to the door. Chicago, so no New York track data is laid over it.
    private let steps = [
        Step(metres: 200, bearing: 0, seconds: 150), Step(metres: 230, bearing: 90, seconds: 170), Step(metres: 170, bearing: 0, seconds: 130),
        Step(metres: 2_000, bearing: 0, seconds: 300, ride: ("Red", "Lake", "Chicago")),
        Step(metres: 150, bearing: 90, seconds: 110), Step(metres: 100, bearing: 0, seconds: 70),
        Step(metres: 1_500, bearing: 90, seconds: 240, ride: ("Blue", "Grand", "Division")),
        Step(metres: 120, bearing: 180, seconds: 90), Step(metres: 180, bearing: 90, seconds: 130), Step(metres: 100, bearing: 180, seconds: 70),
    ]

    private func makeRoute() throws -> RouteOption {
        var here = start, clock = 1_200.0
        let json: [[String: Any]] = steps.map { step in
            let from = here
            let count = step.ride == nil ? 1 : 10
            let points = (0...count).map { RadarGeometry.destination(from: from, bearingDegrees: step.bearing, distanceMeters: step.metres * Double($0) / Double(count)) }
            here = points.last!
            var out: [String: Any] = ["travelMode": step.ride == nil ? "WALK" : "TRANSIT", "staticDuration": "\(step.seconds)s",
                                      "polyline": ["encodedPolyline": Self.encode(points)]]
            if let ride = step.ride {
                func stop(_ name: String, _ at: CLLocationCoordinate2D) -> [String: Any] {
                    ["name": name, "location": ["latLng": ["latitude": at.latitude, "longitude": at.longitude]]]
                }
                let leaves = now.addingTimeInterval(clock)
                clock += Double(step.seconds) + 600
                out["transitDetails"] = [
                    "headsign": "Howard", "stopCount": 3,
                    "stopDetails": ["departureStop": stop(ride.from, from), "arrivalStop": stop(ride.to, here),
                                    "departureTime": Formatters.iso8601.string(from: leaves),
                                    "arrivalTime": Formatters.iso8601.string(from: leaves.addingTimeInterval(Double(step.seconds)))],
                    "transitLine": ["name": "\(ride.line) Line", "nameShort": ride.line, "color": "#c60c30",
                                    "agencies": [["name": "Chicago Transit Authority"]],
                                    "vehicle": ["type": "SUBWAY", "name": ["text": "Subway"]]] as [String: Any],
                ] as [String: Any]
            }
            return out
        }
        // The provider's own total is longer than what is left of any walk: never read as one.
        let body: [String: Any] = ["routes": [["duration": "3000s", "distanceMeters": 4_750, "legs": [["steps": json]]] as [String: Any]]]
        return try XCTUnwrap(GoogleTransitService.routeOptions(fromResponse: JSONSerialization.data(withJSONObject: body)).first)
    }

    private static func encode(_ points: [CLLocationCoordinate2D]) -> String {
        var out = "", last = (0, 0)
        func add(_ value: Int) {
            var bits = value < 0 ? ~(value << 1) : value << 1
            while bits >= 0x20 { out.unicodeScalars.append(UnicodeScalar(UInt8((0x20 | (bits & 0x1F)) + 63))); bits >>= 5 }
            out.unicodeScalars.append(UnicodeScalar(UInt8(bits + 63)))
        }
        for point in points {
            let next = (Int((point.latitude * 1e5).rounded()), Int((point.longitude * 1e5).rounded()))
            add(next.0 - last.0); add(next.1 - last.1)
            last = next
        }
        return out
    }

    // MARK: Driving it

    private var navigation: NavigationViewModel!
    private var path: TransitPath!

    private func begin() throws -> RouteOption {
        let route = try makeRoute()
        XCTAssertEqual(route.transitSegments.count, steps.count, "one segment per instruction, as sent")
        navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        navigation.clock = { [unowned self] in now }
        navigation.start(route: route, destinationName: "Home", destinationCoordinate: route.coordinates.last!, mode: .transit)
        path = TransitPath(route.coordinates)
        return route
    }

    private func guidance() -> TransitGuidance {
        TransitGuidance(leg: navigation.transitGuidanceLeg, destinationName: "Home", usesMiles: true)
    }

    /// Metres along the trip at which leg after leg ends: 600, 2600, 2850, 4350, 4750.
    private let stationA = 600.0, exitA = 2_600.0, stationB = 2_850.0, exitB = 4_350.0, door = 4_750.0

    /// A fix every 10 m on foot, every 60 m on the train, one a few seconds apart.
    private func move(from: Double, to: Double, by step: Double, check: (Double) throws -> Void) rethrows {
        for metres in stride(from: from, through: to, by: step) {
            now += 7
            let verdict = navigation.update(with: CLLocation(coordinate: path.point(at: metres)!, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: now))
            XCTAssertEqual("\(verdict)", "taken", "at \(metres) m")
            try check(metres)
        }
    }

    // MARK: Tests

    func testBoardIsSaidOnlyAtEachStationOnTheWholeTrip() throws {
        _ = try begin()
        XCTAssertEqual(guidance().phase, .walkToStop, "before any fix")
        XCTAssertEqual(navigation.transitGuidanceLeg.metresLeft ?? 0, stationA, accuracy: 3)

        try move(from: 0, to: 540, by: 10) { metres in
            XCTAssertEqual(guidance().phase, .walkToStop, "\(metres) m into the walk")
            XCTAssertEqual(guidance().title, "Walk to Lake station")
            XCTAssertEqual(try XCTUnwrap(navigation.transitGuidanceLeg.metresLeft), stationA - metres, accuracy: 6)
        }
        var boardedAt: Double?
        move(from: 550, to: 600, by: 10) { metres in
            if guidance().phase == .board, boardedAt == nil { boardedAt = metres }
        }
        XCTAssertEqual(try XCTUnwrap(boardedAt), stationA - TransitGuidance.atStopMetres, accuracy: 15)
        XCTAssertEqual(guidance().phase, .board, "on the platform")
        XCTAssertEqual(guidance().title, "Board the Red train")

        move(from: 660, to: 2_580, by: 60) { XCTAssertEqual(guidance().phase, .ride, "\($0) m") }
        XCTAssertEqual(guidance().title, "Exit train at Chicago")
        XCTAssertEqual(guidance().transfer, "Transfer to the Blue train")

        try move(from: exitA + 20, to: stationB - 60, by: 10) { metres in
            XCTAssertEqual(guidance().phase, .walkToStop, "\(metres - exitA) m into the change")
            XCTAssertEqual(guidance().title, "Walk to Grand station")
            XCTAssertEqual(try XCTUnwrap(navigation.transitGuidanceLeg.metresLeft), stationB - metres, accuracy: 6)
        }
        move(from: stationB - 20, to: stationB, by: 10) { XCTAssertEqual(guidance().phase, .board, "\($0) m") }
        XCTAssertEqual(guidance().title, "Board the Blue train")

        move(from: stationB + 60, to: exitB - 20, by: 60) { XCTAssertEqual(guidance().phase, .ride, "\($0) m") }
        XCTAssertNil(guidance().transfer)

        try move(from: exitB + 20, to: door - 80, by: 10) { metres in
            XCTAssertEqual(guidance().phase, .walkToDestination, "\(door - metres) m from the door")
            XCTAssertEqual(try XCTUnwrap(navigation.transitGuidanceLeg.metresLeft), door - metres, accuracy: 6)
        }
    }

    func testTheWalksTimeCoversEveryInstructionLeft() throws {
        _ = try begin()
        XCTAssertEqual(try XCTUnwrap(navigation.transitGuidanceLeg.secondsLeft), 450, accuracy: 3)
        move(from: 0, to: 170, by: 10) { _ in }
        // 30 m from the first corner, with 430 of 600 m to go.
        XCTAssertEqual(try XCTUnwrap(navigation.transitGuidanceLeg.secondsLeft), 450 * 430 / 600, accuracy: 6)
    }

    func testTheMapIsFramedToTheStationNotTheCorner() throws {
        let route = try begin()
        move(from: 0, to: 170, by: 10) { _ in }
        let ahead = navigation.currentLegAhead
        XCTAssertEqual(TransitPath(ahead).length, 430, accuracy: 6)
        let station = MKMapPoint(path.point(at: stationA)!)
        XCTAssertLessThan(MKMapPoint(try XCTUnwrap(ahead.last)).distance(to: station), 2)
        let framed = try XCTUnwrap(TransitLegFraming.rect(ahead: ahead, from: navigation.matchedCoordinate))
        XCTAssertTrue(framed.insetBy(dx: -1, dy: -1).contains(station))
        XCTAssertFalse(framed.contains(MKMapPoint(route.coordinates.last!)), "only this leg")
    }

    func testABadFixNeitherBoardsNorMovesTheTrip() throws {
        _ = try begin()
        move(from: 0, to: 300, by: 10) { _ in }
        let before = navigation.transitGuidanceLeg.metresLeft
        now += 7
        // Under the station's roof: somewhere within a kilometre of it.
        _ = navigation.update(with: CLLocation(coordinate: path.point(at: stationA)!, altitude: 0, horizontalAccuracy: 1_000, verticalAccuracy: 5, timestamp: now))
        XCTAssertEqual(guidance().phase, .walkToStop)
        XCTAssertEqual(navigation.transitGuidanceLeg.metresLeft, before)
    }
}
