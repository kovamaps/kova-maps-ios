import CoreLocation
import XCTest
@testable import Waypoint

final class NavigationMotionPredictorTests: XCTestCase {
    private let epoch = Date(timeIntervalSince1970: 1_000)
    private func fix(_ seconds: Double, latitude: Double, speed: Double = -1,
                     bearing: Double = 0, path: [CLLocationCoordinate2D] = []) -> MapboxPuckState {
        MapboxPuckState(coordinate: .init(latitude: latitude, longitude: -74), bearing: bearing,
                       isNavigating: true, headingAccuracy: 20, accuracyMetres: 5,
                       timestamp: epoch.addingTimeInterval(seconds), speed: speed, predictionPath: path)
    }

    /// Approaching a right-angle corner the map starts turning before the car reaches it, and
    /// the heading moves steadily rather than jumping at the corner.
    func testCameraHeadingSweepsThroughACornerInsteadOfJumping() throws {
        // North for about 111 m, then due east.
        let path = [CLLocationCoordinate2D(latitude: 40, longitude: -74),
                    CLLocationCoordinate2D(latitude: 40.001, longitude: -74),
                    CLLocationCoordinate2D(latitude: 40.001, longitude: -73.99)]
        var predictor = NavigationMotionPredictor()
        _ = predictor.ingest(fix(0, latitude: 40, speed: 10, path: path))
        // Far from the corner: straight up the road.
        XCTAssertEqual(try XCTUnwrap(predictor.cameraBearing(at: epoch.addingTimeInterval(0.2))), 0, accuracy: 0.5)

        // 5 m short of the corner, looking 8 m ahead: already part-way round, while the piece
        // of road under the car still points north.
        let near = MapboxPuckState(coordinate: .init(latitude: 40.000955, longitude: -74), bearing: 0, isNavigating: true,
                                   headingAccuracy: 20, accuracyMetres: 5, timestamp: epoch.addingTimeInterval(11), speed: 10,
                                   predictionPath: [.init(latitude: 40.000955, longitude: -74)] + path.dropFirst())
        _ = predictor.ingest(near)
        let turning = try XCTUnwrap(predictor.cameraBearing(at: epoch.addingTimeInterval(11)))
        XCTAssertGreaterThan(turning, 15)
        XCTAssertLessThan(turning, 75)
        XCTAssertEqual(try XCTUnwrap(predictor.bearing(at: epoch.addingTimeInterval(11))), 0, accuracy: 0.5)
    }

    func testCameraLookAheadGrowsWithSpeedWithinLimits() {
        XCTAssertEqual(NavigationMotionPredictor.cameraLookAhead(speed: 2), 8)
        XCTAssertEqual(NavigationMotionPredictor.cameraLookAhead(speed: 20), 16)
        XCTAssertEqual(NavigationMotionPredictor.cameraLookAhead(speed: 60), 25)
    }

    func testHeadingUpdatesDoNotResetPositionVelocity() throws {
        var predictor = NavigationMotionPredictor()
        _ = predictor.ingest(fix(0, latitude: 40))
        _ = predictor.ingest(fix(1, latitude: 40.0001))
        let before = try XCTUnwrap(predictor.coordinate(at: epoch.addingTimeInterval(1.5)))
        _ = predictor.ingest(fix(1, latitude: 40.0001, bearing: 90))
        let after = try XCTUnwrap(predictor.coordinate(at: epoch.addingTimeInterval(1.5)))
        XCTAssertEqual(after.latitude, before.latitude, accuracy: 0.0000001)
        XCTAssertGreaterThan(after.latitude, 40.0001)
    }

    func testOutOfOrderLocationCannotMovePredictionBackwards() {
        var predictor = NavigationMotionPredictor()
        _ = predictor.ingest(fix(2, latitude: 40.0002))
        _ = predictor.ingest(fix(1, latitude: 40.0001))
        XCTAssertEqual(predictor.fix?.coordinate.latitude, 40.0002)
    }

    func testStationaryFixStopsPrediction() throws {
        var predictor = NavigationMotionPredictor()
        _ = predictor.ingest(fix(0, latitude: 40))
        _ = predictor.ingest(fix(1, latitude: 40.0001))
        _ = predictor.ingest(fix(2, latitude: 40.0001, speed: 0))
        XCTAssertEqual(try XCTUnwrap(predictor.coordinate(at: epoch.addingTimeInterval(3))).latitude, 40.0001)
    }

    func testLongGapDoesNotReuseOldVelocity() throws {
        var predictor = NavigationMotionPredictor()
        _ = predictor.ingest(fix(0, latitude: 40))
        _ = predictor.ingest(fix(1, latitude: 40.0001))
        _ = predictor.ingest(fix(6, latitude: 40.0002))
        XCTAssertEqual(try XCTUnwrap(predictor.coordinate(at: epoch.addingTimeInterval(7))).latitude, 40.0002)
    }

    func testPredictionTurnsAlongRouteRatherThanCuttingCorner() throws {
        var predictor = NavigationMotionPredictor()
        let start = CLLocationCoordinate2D(latitude: 40, longitude: -74)
        let corner = CLLocationCoordinate2D(latitude: 40.00005, longitude: -74)
        let end = CLLocationCoordinate2D(latitude: 40.00005, longitude: -73.999)
        _ = predictor.ingest(fix(0, latitude: start.latitude, speed: 10, path: [start, corner, end]))
        let predicted = try XCTUnwrap(predictor.coordinate(at: epoch.addingTimeInterval(1)))
        XCTAssertEqual(try XCTUnwrap(predictor.bearing(at: epoch.addingTimeInterval(1))), 90, accuracy: 0.1)
        XCTAssertEqual(predicted.latitude, corner.latitude, accuracy: 0.0000001)
        XCTAssertGreaterThan(predicted.longitude, corner.longitude)
        XCTAssertLessThan(predicted.longitude, end.longitude)
    }

    func testLostSignalPredictionIsBounded() throws {
        var predictor = NavigationMotionPredictor()
        _ = predictor.ingest(fix(0, latitude: 40))
        _ = predictor.ingest(fix(1, latitude: 40.0001))
        let held = try XCTUnwrap(predictor.coordinate(at: epoch.addingTimeInterval(2.6)))
        let later = try XCTUnwrap(predictor.coordinate(at: epoch.addingTimeInterval(60)))
        XCTAssertEqual(held.latitude, later.latitude)
    }
}
