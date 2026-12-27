import CoreLocation
import XCTest
@testable import Waypoint

/// The camera approach from the first warning to the camera falling behind.
@MainActor
final class CameraApproachTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let pole = CLLocationCoordinate2D(latitude: 40.588927, longitude: -73.965361)

    private func camera(_ type: SpeedCamera.CameraType = .fixedRadar, northMetres: Double = 0) -> SpeedCamera {
        SpeedCamera(id: UUID(), coordinate: RadarGeometry.destination(from: pole, bearingDegrees: 0, distanceMeters: northMetres),
                    headingDegrees: 180, beamAngle: 60, rangeMeters: 120, type: type, maxSpeedKph: 40)
    }

    private func alert(_ camera: SpeedCamera, _ metres: Double, over: Bool = false) -> SpeedCameraAlert {
        SpeedCameraAlert(camera: camera, level: metres > 120 ? .approaching : .inZone, distanceMeters: max(0, metres - 120),
                         isOverLimit: over, metresToCamera: metres)
    }

    func testCountsDownToTheCameraItselfThenSaysNowAndGoesOncePassed() {
        let camera = camera()
        var approach = CameraApproach()
        var said: [String?] = []
        for (second, metres) in [240.0, 150, 60, 12, 3].enumerated() {
            approach.update(alert(camera, metres), at: start.addingTimeInterval(Double(second)), usesMiles: true)
            XCTAssertNotNil(approach.warnedType)
            said.append(approach.distance)
        }
        // Still counting inside the coverage (120 m), where the warning itself has no distance.
        XCTAssertEqual(said, ["800 ft", "500 ft", "200 ft", nil, nil])
        approach.update(nil, at: start.addingTimeInterval(5), usesMiles: true)
        XCTAssertNil(approach.warnedType, "gone at once when the camera is behind")
        XCTAssertNil(approach.distance)
    }

    func testDistanceNeverClimbsBackWithGPSNoise() {
        let camera = camera()
        var approach = CameraApproach()
        approach.update(alert(camera, 100), at: start, usesMiles: false)
        approach.update(alert(camera, 118), at: start.addingTimeInterval(1), usesMiles: false)
        XCTAssertEqual(approach.distance, "100 m")
        // Well back: the car turned round or the route changed.
        approach.update(alert(camera, 190), at: start.addingTimeInterval(2), usesMiles: false)
        XCTAssertEqual(approach.distance, "190 m")
    }

    func testDrivingAwayFromAPassedCameraDropsTheDistanceWhileItStillWarns() {
        let camera = camera()
        var approach = CameraApproach()
        approach.update(alert(camera, 20), at: start, usesMiles: true)
        approach.update(alert(camera, 70), at: start.addingTimeInterval(1), usesMiles: true)
        XCTAssertNil(approach.distance)
    }

    func testOneLostFixDoesNotResetTheDistance() {
        let camera = camera()
        var approach = CameraApproach()
        approach.update(alert(camera, 200), at: start, usesMiles: true)
        approach.update(nil, at: start.addingTimeInterval(1), usesMiles: true)
        XCTAssertNotNil(approach.warnedType, "still 200 m short of it")
        approach.update(nil, at: start.addingTimeInterval(4), usesMiles: true)
        XCTAssertNil(approach.warnedType)
    }

    func testTheNextCameraStartsItsOwnCount() {
        let first = camera(), second = camera(northMetres: 300)
        var approach = CameraApproach()
        approach.update(alert(first, 5), at: start, usesMiles: true)
        approach.update(alert(second, 240), at: start.addingTimeInterval(1), usesMiles: true)
        XCTAssertEqual(approach.distance, "800 ft")
    }

    func testTollsAndTrafficCamerasGetNoEnforcementDistance() {
        var approach = CameraApproach()
        approach.update(alert(camera(), 100), at: start, usesMiles: true)
        approach.update(alert(camera(.tollGantry), 100), at: start.addingTimeInterval(1), usesMiles: true)
        XCTAssertNil(approach.warnedType)
    }
}
