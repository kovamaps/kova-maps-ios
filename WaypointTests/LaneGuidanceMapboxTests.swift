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
        // The junction itself has no lanes; one ~22 m north does.
        let data = response([
            #"{"location":[-81.3080,28.4400]}"#,
            #"{"location":[-81.3080,28.4402],"lanes":[{"valid":true,"indications":["left"]},{"valid":false,"indications":["straight"]}]}"#,
        ])
        XCTAssertNil(try LaneGuidanceService.mapboxRaw(from: data, at: junction))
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

    func testPicksVisitByDistanceAlongRoute() {
        // First pass 12 m east of the junction (straight through), the turn itself ~1 km on,
        // exactly on the junction. The old nearest-point search took the closer, later pass
        // only by luck; this must take the pass at the distance navigation reports.
        let firstPass = line(from: CLLocationCoordinate2D(latitude: 28.4380, longitude: -81.30788), count: 25, bearing: 0)
        let loop = line(from: firstPass.last!, count: 15, bearing: 90)
        let back = line(from: loop.last!, count: 40, bearing: 270, step: 15)
        let route = firstPass + loop + back + line(from: junction, count: 20, bearing: 270)
        let early = LaneGuidanceService.junctionTrace(route, around: junction, alongMetres: 200)
        let late = LaneGuidanceService.junctionTrace(route, around: junction, alongMetres: 1_380)
        XCTAssertNotNil(early); XCTAssertNotNil(late)
        // Northbound on the first pass, westbound on the second.
        XCTAssertEqual(early!.inBearing, 0, accuracy: 15)
        XCTAssertEqual(late!.outBearing, 270, accuracy: 15)
    }

    func testForkArmsGetDifferentExitBearings() {
        // A highway splitting 6 degrees either side: 200 m on, the arms are far enough apart
        // that the rounded way-out differs.
        let approach = line(from: CLLocationCoordinate2D(latitude: 28.4370, longitude: -81.3080), count: 17, bearing: 0)
        let left = approach + line(from: junction, count: 16, bearing: 354).dropFirst()
        let right = approach + line(from: junction, count: 16, bearing: 6).dropFirst()
        let a = LaneGuidanceService.junctionTrace(left, around: junction, alongMetres: 320)!
        let b = LaneGuidanceService.junctionTrace(right, around: junction, alongMetres: 320)!
        XCTAssertNotEqual(Int((a.outBearing / 10).rounded()) * 10 % 360, Int((b.outBearing / 10).rounded()) * 10 % 360)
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
