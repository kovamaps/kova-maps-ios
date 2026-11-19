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

    func testApproachPathUsesFirstVisit() {
        // Out through the junction, round a loop, and back through it.
        let route: [CLLocationCoordinate2D] = (0..<60).map { i in
            let t = Double(i)
            return i < 30
                ? CLLocationCoordinate2D(latitude: 28.4370 + t * 0.0002, longitude: -81.3080)
                : CLLocationCoordinate2D(latitude: 28.4430 - (t - 30) * 0.0002, longitude: -81.3075)
        }
        let path = LaneGuidanceService.approachPath(route, around: junction)
        XCTAssertFalse(path.isEmpty)
        // Heading north on the first visit: the last point is north of the first.
        XCTAssertGreaterThan(path.last!.latitude, path.first!.latitude)
    }
}
