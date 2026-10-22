import CoreLocation
import MapKit
import SwiftUI
import XCTest
@testable import Waypoint

/// The cone geometry is what the driver trusts to mean "this camera can see me here", and the
/// alert logic decides whether the phone buzzes at 60mph. Both are pinned down here rather than
/// judged by eye on a map.
final class RadarGeometryTests: XCTestCase {
    private let pole = CLLocationCoordinate2D(latitude: 40.7128, longitude: -74.0060)

    func testDestinationLandsAtTheRequestedDistanceAndBearing() {
        for bearing in stride(from: 0.0, to: 360, by: 45) {
            let point = RadarGeometry.destination(from: pole, bearingDegrees: bearing, distanceMeters: 100)
            XCTAssertEqual(RadarGeometry.distance(from: pole, to: point), 100, accuracy: 0.01)
            XCTAssertEqual(
                RadarGeometry.angularDifference(from: bearing, to: RadarGeometry.bearing(from: pole, to: point)),
                0, accuracy: 0.01
            )
        }
    }

    func testDueNorthOnlyChangesLatitude() {
        let point = RadarGeometry.destination(from: pole, bearingDegrees: 0, distanceMeters: 1_000)
        XCTAssertGreaterThan(point.latitude, pole.latitude)
        XCTAssertEqual(point.longitude, pole.longitude, accuracy: 1e-9)
    }

    func testAngularDifferenceTakesTheShortWayAcrossNorth() {
        XCTAssertEqual(RadarGeometry.angularDifference(from: 350, to: 10), 20, accuracy: 1e-9)
        XCTAssertEqual(RadarGeometry.angularDifference(from: 10, to: 350), -20, accuracy: 1e-9)
        XCTAssertEqual(RadarGeometry.angularDifference(from: 90, to: 270).magnitude, 180, accuracy: 1e-9)
    }

    func testSectorStartsAtThePoleAndItsArcSitsOnTheRadius() {
        let sector = RadarGeometry.sector(origin: pole, headingDegrees: 90, beamAngle: 40, radiusMeters: 80)
        XCTAssertEqual(sector.first?.latitude, pole.latitude)
        XCTAssertEqual(sector.first?.longitude, pole.longitude)
        for point in sector.dropFirst() {
            XCTAssertEqual(RadarGeometry.distance(from: pole, to: point), 80, accuracy: 0.01)
        }
    }

    func testSectorEdgesAreHalfTheBeamEitherSideOfTheHeading() {
        let sector = RadarGeometry.sector(origin: pole, headingDegrees: 90, beamAngle: 40, radiusMeters: 80)
        let firstEdge = RadarGeometry.bearing(from: pole, to: sector[1])
        let lastEdge = RadarGeometry.bearing(from: pole, to: sector[sector.count - 1])
        XCTAssertEqual(firstEdge, 70, accuracy: 0.01)
        XCTAssertEqual(lastEdge, 110, accuracy: 0.01)
    }

    /// A camera facing north has a beam straddling 0°, which is where naive bearing arithmetic
    /// produces a cone spun the long way round.
    func testSectorAcrossNorthStaysNarrow() {
        let sector = RadarGeometry.sector(origin: pole, headingDegrees: 0, beamAngle: 60, radiusMeters: 100)
        for point in sector.dropFirst() {
            let offset = RadarGeometry.angularDifference(from: 0, to: RadarGeometry.bearing(from: pole, to: point))
            XCTAssertLessThanOrEqual(offset.magnitude, 30.01)
        }
    }

    func testArcIsSmoothEnoughToDraw() {
        let sector = RadarGeometry.sector(origin: pole, headingDegrees: 0, beamAngle: 60, radiusMeters: 100)
        // 60° at ≤5° a step is at least 12 steps, 13 arc points, plus the pole.
        XCTAssertGreaterThanOrEqual(sector.count, 14)
    }

    func testFullCircleHasNoPoleSeam() {
        let ring = RadarGeometry.sector(origin: pole, headingDegrees: 0, beamAngle: 360, radiusMeters: 50)
        XCTAssertGreaterThanOrEqual(ring.count, 12)
        for point in ring {
            XCTAssertEqual(RadarGeometry.distance(from: pole, to: point), 50, accuracy: 0.01)
        }
        // A ring that ended where it started would draw a zero-length edge MapKit renders as a nick.
        XCTAssertGreaterThan(RadarGeometry.distance(from: ring[0], to: ring[ring.count - 1]), 1)
    }

    func testDegenerateInputsProduceNoPolygon() {
        XCTAssertTrue(RadarGeometry.sector(origin: pole, headingDegrees: 0, beamAngle: 40, radiusMeters: 0).isEmpty)
        XCTAssertTrue(RadarGeometry.sector(origin: pole, headingDegrees: 0, beamAngle: 0, radiusMeters: 80).isEmpty)
    }

    func testInsideMeansWithinRangeAndWithinTheBeam() {
        let camera = makeCamera(heading: 90, beam: 40, range: 100)
        let ahead = RadarGeometry.destination(from: pole, bearingDegrees: 90, distanceMeters: 60)
        let edge = RadarGeometry.destination(from: pole, bearingDegrees: 108, distanceMeters: 60)
        let beside = RadarGeometry.destination(from: pole, bearingDegrees: 130, distanceMeters: 60)
        let behind = RadarGeometry.destination(from: pole, bearingDegrees: 270, distanceMeters: 20)
        let beyond = RadarGeometry.destination(from: pole, bearingDegrees: 90, distanceMeters: 120)

        XCTAssertTrue(RadarGeometry.isInside(ahead, coverageOf: camera))
        XCTAssertTrue(RadarGeometry.isInside(edge, coverageOf: camera))
        XCTAssertFalse(RadarGeometry.isInside(beside, coverageOf: camera))
        XCTAssertFalse(RadarGeometry.isInside(behind, coverageOf: camera))
        XCTAssertFalse(RadarGeometry.isInside(beyond, coverageOf: camera))
    }

    func testDirectionlessCameraCoversEveryWay() {
        let camera = makeCamera(heading: 0, beam: 360, range: 100)
        for bearing in [0.0, 120, 240] {
            let point = RadarGeometry.destination(from: pole, bearingDegrees: bearing, distanceMeters: 90)
            XCTAssertTrue(RadarGeometry.isInside(point, coverageOf: camera))
        }
    }

    private func makeCamera(heading: Double, beam: Double, range: Double) -> SpeedCamera {
        SpeedCamera(
            id: UUID(), coordinate: pole, headingDegrees: heading,
            beamAngle: beam, rangeMeters: range, type: .fixedRadar
        )
    }
}

final class SpeedCameraAlertTests: XCTestCase {
    private let pole = CLLocationCoordinate2D(latitude: 51.5007, longitude: -0.1246)

    /// A camera on the pole facing south, watching the road the car drives north along.
    private func southFacingCamera(maxSpeedKph: Int? = nil, type: SpeedCamera.CameraType = .fixedRadar) -> SpeedCamera {
        SpeedCamera(
            id: UUID(), coordinate: pole, headingDegrees: 180,
            beamAngle: 40, rangeMeters: 100, type: type, maxSpeedKph: maxSpeedKph
        )
    }

    private func car(metresSouthOfPole distance: Double, course: Double = 0, speed: Double = 15) -> CLLocation {
        let coordinate = RadarGeometry.destination(from: pole, bearingDegrees: 180, distanceMeters: distance)
        return CLLocation(
            coordinate: coordinate, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: course, courseAccuracy: 5, speed: speed, speedAccuracy: 1, timestamp: Date()
        )
    }

    func testLookaheadScalesWithSpeedWithinBounds() {
        XCTAssertEqual(SpeedCameraAlertEvaluator.lookaheadMeters(speedMetersPerSecond: 0), 250)
        XCTAssertEqual(SpeedCameraAlertEvaluator.lookaheadMeters(speedMetersPerSecond: 20), 400)
        XCTAssertEqual(SpeedCameraAlertEvaluator.lookaheadMeters(speedMetersPerSecond: 60), 800)
    }

    func testDrivingTowardTheConeRaisesAnApproachingAlertWithDistanceToTheZone() throws {
        let alert = try XCTUnwrap(SpeedCameraAlertEvaluator.evaluate(
            location: car(metresSouthOfPole: 300), cameras: [southFacingCamera()]
        ))
        XCTAssertEqual(alert.level, .approaching)
        // The zone starts 100m short of the pole, so ~200m from the car.
        XCTAssertEqual(alert.distanceMeters, 200, accuracy: SpeedCameraAlertEvaluator.sampleSpacingMeters)
    }

    func testInsideTheConeIsInZone() throws {
        let alert = try XCTUnwrap(SpeedCameraAlertEvaluator.evaluate(
            location: car(metresSouthOfPole: 50), cameras: [southFacingCamera()]
        ))
        XCTAssertEqual(alert.level, .inZone)
        XCTAssertEqual(alert.distanceMeters, 0)
    }

    /// The whole point of projecting the course: a camera nearby that the road never enters
    /// must stay quiet.
    func testDrivingAwayRaisesNothing() {
        XCTAssertNil(SpeedCameraAlertEvaluator.evaluate(
            location: car(metresSouthOfPole: 300, course: 180), cameras: [southFacingCamera()]
        ))
    }

    func testCrossStreetCameraStaysQuiet() {
        // Car 150m south of the pole heading east: its path never crosses a cone pointing south.
        XCTAssertNil(SpeedCameraAlertEvaluator.evaluate(
            location: car(metresSouthOfPole: 150, course: 90), cameras: [southFacingCamera()]
        ))
    }

    func testParkedCarGetsNoApproachingAlert() {
        // At a standstill the GPS course is noise, so only being inside a zone counts.
        XCTAssertNil(SpeedCameraAlertEvaluator.evaluate(
            location: car(metresSouthOfPole: 200, speed: 0), cameras: [southFacingCamera()]
        ))
    }

    func testBeyondLookaheadRaisesNothing() {
        XCTAssertNil(SpeedCameraAlertEvaluator.evaluate(
            location: car(metresSouthOfPole: 900, speed: 10), cameras: [southFacingCamera()]
        ))
    }

    func testInZoneOutranksACloserApproach() throws {
        let behind = southFacingCamera()
        let nextOne = SpeedCamera(
            id: UUID(),
            coordinate: RadarGeometry.destination(from: pole, bearingDegrees: 0, distanceMeters: 150),
            headingDegrees: 180, beamAngle: 40, rangeMeters: 100, type: .redLight
        )
        let alert = try XCTUnwrap(SpeedCameraAlertEvaluator.evaluate(
            location: car(metresSouthOfPole: 20), cameras: [nextOne, behind]
        ))
        XCTAssertEqual(alert.camera.id, behind.id)
        XCTAssertEqual(alert.level, .inZone)
    }

    func testOverLimitOnlyWhenTheLimitIsKnown() throws {
        // 15 m/s is 54 km/h.
        let limited = try XCTUnwrap(SpeedCameraAlertEvaluator.evaluate(
            location: car(metresSouthOfPole: 50), cameras: [southFacingCamera(maxSpeedKph: 50)]
        ))
        XCTAssertTrue(limited.isOverLimit)

        let unknown = try XCTUnwrap(SpeedCameraAlertEvaluator.evaluate(
            location: car(metresSouthOfPole: 50), cameras: [southFacingCamera()]
        ))
        XCTAssertFalse(unknown.isOverLimit)
    }
}

final class SpeedCameraParsingTests: XCTestCase {
    private func parse(_ json: String) throws -> [SpeedCamera] {
        try SpeedCameraService.parseOverpass(Data(json.utf8))
    }

    func testDirectionFormats() {
        XCTAssertEqual(SpeedCameraService.parseDirections("90"), [90])
        XCTAssertEqual(SpeedCameraService.parseDirections("-90"), [270])
        XCTAssertEqual(SpeedCameraService.parseDirections("NE"), [45])
        XCTAssertEqual(SpeedCameraService.parseDirections("ssw"), [202.5])
        XCTAssertEqual(SpeedCameraService.parseDirections("90;270"), [90, 270])
        XCTAssertEqual(SpeedCameraService.parseDirections("forward"), [])
        XCTAssertEqual(SpeedCameraService.parseDirections(nil), [])
    }

    func testEnforcementKinds() {
        XCTAssertEqual(SpeedCameraService.cameraType(forEnforcement: nil), .fixedRadar)
        XCTAssertEqual(SpeedCameraService.cameraType(forEnforcement: "maxspeed"), .fixedRadar)
        XCTAssertEqual(SpeedCameraService.cameraType(forEnforcement: "traffic_signals"), .redLight)
        XCTAssertEqual(SpeedCameraService.cameraType(forEnforcement: "average_speed"), .averageSpeed)
        XCTAssertNil(SpeedCameraService.cameraType(forEnforcement: "toll"))
        XCTAssertNil(SpeedCameraService.cameraType(forEnforcement: "check"))
    }

    func testBareSpeedCameraNodeWithDirection() throws {
        let cameras = try parse("""
        {"elements":[{"type":"node","id":42,"lat":40.7,"lon":-73.9,
          "tags":{"highway":"speed_camera","direction":"180","maxspeed":"25 mph"}}]}
        """)
        let camera = try XCTUnwrap(cameras.first)
        XCTAssertEqual(cameras.count, 1)
        XCTAssertEqual(camera.type, .fixedRadar)
        XCTAssertEqual(camera.headingDegrees, 180)
        XCTAssertEqual(camera.beamAngle, SpeedCamera.CameraType.fixedRadar.defaultBeamAngle)
        XCTAssertEqual(camera.maxSpeedKph, 40)
    }

    /// No direction means no cone — drawing one would be pointing it a way nobody said it points.
    func testMissingDirectionBecomesADisc() throws {
        let camera = try XCTUnwrap(parse("""
        {"elements":[{"type":"node","id":7,"lat":40.7,"lon":-73.9,"tags":{"highway":"speed_camera"}}]}
        """).first)
        XCTAssertTrue(camera.isOmnidirectional)
    }

    func testTwoWayCameraGetsTwoConesWithDistinctStableIDs() throws {
        let json = """
        {"elements":[{"type":"node","id":9,"lat":40.7,"lon":-73.9,
          "tags":{"highway":"speed_camera","direction":"0;180"}}]}
        """
        let first = try parse(json)
        let again = try parse(json)
        XCTAssertEqual(first.count, 2)
        XCTAssertNotEqual(first[0].id, first[1].id)
        // Same data, same ids — or every refresh would rebuild every marker.
        XCTAssertEqual(first.map(\.id), again.map(\.id))
    }

    func testRelationDeviceTakesTheRelationsKindAndLimit() throws {
        let cameras = try parse("""
        {"elements":[
          {"type":"node","id":100,"lat":40.7,"lon":-73.9,"tags":{"direction":"W"}},
          {"type":"node","id":101,"lat":40.71,"lon":-73.91},
          {"type":"relation","id":5,
            "members":[{"type":"node","ref":100,"role":"device"},{"type":"node","ref":101,"role":"from"}],
            "tags":{"type":"enforcement","enforcement":"traffic_signals","maxspeed":"50"}}
        ]}
        """)
        XCTAssertEqual(cameras.count, 1, "Only the device is a camera, not the relation's other members")
        let camera = try XCTUnwrap(cameras.first)
        XCTAssertEqual(camera.type, .redLight)
        XCTAssertEqual(camera.headingDegrees, 270)
        XCTAssertEqual(camera.maxSpeedKph, 50)
    }

    func testNonSpeedEnforcementIsDropped() throws {
        let cameras = try parse("""
        {"elements":[
          {"type":"node","id":1,"lat":40.7,"lon":-73.9,"tags":{"highway":"speed_camera","enforcement":"toll"}},
          {"type":"node","id":2,"lat":40.7,"lon":-73.9},
          {"type":"relation","id":3,"members":[{"type":"node","ref":2,"role":"device"}],
            "tags":{"type":"enforcement","enforcement":"check"}}
        ]}
        """)
        XCTAssertTrue(cameras.isEmpty)
    }

    func testStableIDsDoNotCollideAcrossNearbyNodes() {
        let ids = Set((0..<2_000).map { SpeedCamera.stableID(osmNodeID: Int64(5_000_000 + $0)) })
        XCTAssertEqual(ids.count, 2_000)
        XCTAssertNotEqual(SpeedCamera.stableID(osmNodeID: 1, index: 0), SpeedCamera.stableID(osmNodeID: 1, index: 1))
    }
}

@MainActor
final class SpeedTrapReportTests: XCTestCase {
    private final class MemoryStore: KeyValueStore {
        var storage: [String: Any] = [:]
        func data(forKey defaultName: String) -> Data? { storage[defaultName] as? Data }
        func set(_ value: Any?, forKey defaultName: String) { storage[defaultName] = value }
    }

    private func fix(course: Double, speed: Double) -> CLLocation {
        CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 40.7, longitude: -73.9),
            altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: course, courseAccuracy: 5, speed: speed, speedAccuracy: 1, timestamp: Date()
        )
    }

    func testAReportedTrapFacesBackAtTheTrafficItMeasures() throws {
        let service = SpeedCameraService(reportStore: MemoryStore())
        service.reportSpeedTrap(at: fix(course: 30, speed: 15))
        let trap = try XCTUnwrap(service.cameras.first)
        XCTAssertEqual(trap.type, .speedTrap)
        XCTAssertEqual(trap.headingDegrees, 210, accuracy: 1e-9)
        XCTAssertFalse(trap.isOmnidirectional)
    }

    func testAReportFromAStandstillHasNoDirection() throws {
        let service = SpeedCameraService(reportStore: MemoryStore())
        service.reportSpeedTrap(at: fix(course: -1, speed: 0))
        XCTAssertTrue(try XCTUnwrap(service.cameras.first).isOmnidirectional)
    }

    func testReportsSurviveARelaunchButNotTheirLifetime() {
        let store = MemoryStore()
        var clock = Date(timeIntervalSince1970: 1_000_000)
        let service = SpeedCameraService(reportStore: store, now: { clock })
        service.reportSpeedTrap(at: fix(course: 0, speed: 10))

        XCTAssertEqual(SpeedCameraService(reportStore: store, now: { clock }).cameras.count, 1)

        clock += SpeedCameraService.reportLifetime + 1
        XCTAssertTrue(SpeedCameraService(reportStore: store, now: { clock }).cameras.isEmpty)

        service.pruneExpiredReports()
        XCTAssertTrue(service.cameras.isEmpty)
    }
}

final class DriveCameraTests: XCTestCase {
    private let car = CLLocationCoordinate2D(latitude: 40.7, longitude: -73.95)

    func testTiltingInPitchesToTheCockpitAndPullsCloser() throws {
        let current = MapCamera(centerCoordinate: car, distance: 3_000, heading: 45, pitch: 0)
        let tilted = try XCTUnwrap(DriveMapController.camera(for: .cockpit, from: current, centeredOn: car))
        XCTAssertEqual(tilted.pitch, DriveMapController.cockpitPitch)
        XCTAssertEqual(tilted.distance, DriveMapController.cockpitDistance)
        XCTAssertEqual(tilted.heading, 45, "Tilting must not also spin the map")
    }

    func testTiltingInDoesNotPullBackAMapAlreadyCloser() throws {
        let current = MapCamera(centerCoordinate: car, distance: 300, heading: 0, pitch: 0)
        let tilted = try XCTUnwrap(DriveMapController.camera(for: .cockpit, from: current, centeredOn: car))
        XCTAssertEqual(tilted.distance, 300)
    }

    func testFlatteningOutReturnsToTopDown() throws {
        let current = MapCamera(centerCoordinate: car, distance: 650, heading: 120, pitch: 60)
        let flat = try XCTUnwrap(DriveMapController.camera(for: .topDown, from: current, centeredOn: nil))
        XCTAssertEqual(flat.pitch, 0)
        XCTAssertEqual(flat.distance, DriveMapController.topDownDistance)
        XCTAssertEqual(flat.heading, 120)
    }

    func testFreeRoamTiltKeepsWhereTheDriverWasLooking() throws {
        let elsewhere = CLLocationCoordinate2D(latitude: 40.75, longitude: -73.98)
        let current = MapCamera(centerCoordinate: elsewhere, distance: 1_000, heading: 0, pitch: 0)
        let tilted = try XCTUnwrap(DriveMapController.camera(for: .cockpit, from: current, centeredOn: nil))
        XCTAssertEqual(tilted.centerCoordinate.latitude, elsewhere.latitude, accuracy: 1e-9)
    }

    func testHeadingFollowUsesCourseWhileMovingAndCompassWhenStopped() {
        func fix(course: Double, speed: Double) -> CLLocation {
            CLLocation(
                coordinate: car, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                course: course, courseAccuracy: 5, speed: speed, speedAccuracy: 1, timestamp: Date()
            )
        }
        XCTAssertEqual(DriveMapController.heading(for: fix(course: 90, speed: 12), compass: 200), 90)
        XCTAssertEqual(DriveMapController.heading(for: fix(course: 90, speed: 0.5), compass: 200), 200)
        XCTAssertEqual(DriveMapController.heading(for: fix(course: -1, speed: 12), compass: 200), 200)
        XCTAssertNil(DriveMapController.heading(for: fix(course: -1, speed: 0), compass: nil))
    }

    func testTrackingCycle() {
        XCTAssertEqual(DriveTrackingMode.freeRoam.next, .centerOnUser)
        XCTAssertEqual(DriveTrackingMode.centerOnUser.next, .headingFollow)
        XCTAssertEqual(DriveTrackingMode.headingFollow.next, .centerOnUser)
    }
}

/// The demo drive is only worth having if it really shows the whole alert sequence, so it's run
/// through the same evaluator a real drive uses.
final class DemoDriveTests: XCTestCase {
    private let pole = CLLocationCoordinate2D(latitude: 48.8698, longitude: 2.3376)

    private func camera(heading: Double, beam: Double = 40, at coordinate: CLLocationCoordinate2D? = nil) -> SpeedCamera {
        SpeedCamera(
            id: UUID(), coordinate: coordinate ?? pole, headingDegrees: heading,
            beamAngle: beam, rangeMeters: 100, type: .fixedRadar
        )
    }

    func testRouteDrivesIntoTheConeAndPastThePole() {
        let target = camera(heading: 135)
        let route = DemoDrive.route(through: target)

        XCTAssertEqual(route.first.map { RadarGeometry.distance(from: $0.coordinate, to: pole) } ?? 0, DemoDrive.leadInMeters, accuracy: 1)
        XCTAssertEqual(route.first?.course ?? 0, 315, accuracy: 0.001, "drives against the way the camera faces")
        XCTAssertTrue(route.allSatisfy { $0.speed == DemoDrive.speedMetersPerSecond })
        // Ends on the far side of the pole, behind the camera.
        let last = try! XCTUnwrap(route.last)
        XCTAssertEqual(RadarGeometry.bearing(from: pole, to: last.coordinate), 315, accuracy: 1)
        XCTAssertGreaterThanOrEqual(RadarGeometry.distance(from: pole, to: last.coordinate), DemoDrive.runOutMeters - 1)
    }

    func testRouteShowsApproachingThenInZoneThenClear() {
        let target = camera(heading: 200)
        let levels = DemoDrive.route(through: target).map {
            SpeedCameraAlertEvaluator.evaluate(location: $0, cameras: [target])?.level
        }

        let firstApproach = try! XCTUnwrap(levels.firstIndex(of: .approaching))
        let firstInZone = try! XCTUnwrap(levels.firstIndex(of: .inZone))
        XCTAssertLessThan(firstApproach, firstInZone)
        XCTAssertNil(levels.last ?? .inZone, "the alert clears once the car is past")
        XCTAssertFalse(levels[firstInZone...].contains(.approaching), "never drops back from in-zone to approaching")
    }

    func testPicksTheNearestCameraThatHasADirection() {
        let near = RadarGeometry.destination(from: pole, bearingDegrees: 0, distanceMeters: 100)
        let far = RadarGeometry.destination(from: pole, bearingDegrees: 0, distanceMeters: 900)
        let disc = camera(heading: 0, beam: 360, at: near)
        let cone = camera(heading: 90, at: far)

        XCTAssertEqual(DemoDrive.pickCamera(near: pole, from: [disc, cone])?.id, cone.id)
        XCTAssertEqual(DemoDrive.pickCamera(near: pole, from: [disc])?.id, disc.id)
        XCTAssertNil(DemoDrive.pickCamera(near: pole, from: []))
    }
}
