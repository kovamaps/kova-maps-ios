import CoreLocation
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

    /// Settings' Tolls switch off: a toll gantry ahead says nothing, a speed camera still does.
    func testSwitchedOffGroupIsNeverAlerted() {
        let toll = southFacingCamera(type: .tollGantry)
        let speed = southFacingCamera(type: .fixedRadar)
        let noTolls: (SpeedCamera.CameraType) -> Bool = { CameraAlertGroup($0) != .tolls }
        XCTAssertNil(SpeedCameraAlertEvaluator.evaluate(location: car(metresSouthOfPole: 150), cameras: [toll], alerting: noTolls))
        XCTAssertNotNil(SpeedCameraAlertEvaluator.evaluate(location: car(metresSouthOfPole: 150), cameras: [speed], alerting: noTolls))
        XCTAssertNotNil(SpeedCameraAlertEvaluator.evaluate(location: car(metresSouthOfPole: 150), cameras: [toll]))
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
        XCTAssertEqual(SpeedCameraService.cameraType(forEnforcement: "toll"), .tollGantry)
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
          {"type":"node","id":1,"lat":40.7,"lon":-73.9,"tags":{"highway":"speed_camera","enforcement":"mindistance"}},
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

    func testReportLocationIgnoresARefusedJumpAndAStaleStart() {
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        let here = fix(course: 0, speed: 10)
        let end = CLLocationCoordinate2D(latitude: 40.71, longitude: -73.9)
        XCTAssertEqual(navigation.speedTrapLocation(browsing: here), here)
        navigation.start(route: RouteOption(coordinates: [here.coordinate, end], travelTime: 90, distanceMeters: 1_110,
                                            summary: "", transitSteps: []), destinationName: "End", destinationCoordinate: end)
        func fixAt(_ coordinate: CLLocationCoordinate2D, after seconds: TimeInterval) -> CLLocation {
            CLLocation(coordinate: coordinate, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                       course: 0, speed: 10, timestamp: here.timestamp.addingTimeInterval(seconds))
        }
        let stale = fixAt(here.coordinate, after: -300)
        XCTAssertEqual(navigation.update(with: stale), .refused)
        XCTAssertNil(navigation.speedTrapLocation(browsing: stale))
        XCTAssertEqual(navigation.update(with: here), .taken)
        let jump = fixAt(.init(latitude: 48.86, longitude: 2.35), after: 1)
        XCTAssertEqual(navigation.update(with: jump), .refused)
        XCTAssertEqual(navigation.speedTrapLocation(browsing: jump), here)
    }

    func testSharedTrapsAreDistinctFromOtherRoadAlerts() {
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        let here = fix(course: 0, speed: 10)
        let end = CLLocationCoordinate2D(latitude: 40.71, longitude: -73.9)
        let ahead = CLLocationCoordinate2D(latitude: 40.704, longitude: -73.9)
        navigation.start(route: RouteOption(coordinates: [here.coordinate, end], travelTime: 90, distanceMeters: 1_110,
                                            summary: "", transitSteps: []), destinationName: "End", destinationCoordinate: end)
        navigation.update(with: here)
        var alerts = [NavigationAlert]()
        navigation.onAlert = { _, alert in alerts.append(alert) }
        navigation.warnAbout([ReportedIncident(kind: .speedTrap, coordinate: ahead, isMine: false),
                              ReportedIncident(kind: .hazard, coordinate: ahead, isMine: false)])
        XCTAssertEqual(alerts, [.speedTrapReport, .road])
        XCTAssertEqual(alerts.map { NavigationNotificationService.Kind(alert: $0) }, [.speedTrapReport, .roadAlert])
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

/// Tolls and traffic webcams: what the OSM and NYC DOT data turn into, and which of them the
/// driver is warned about.
final class TollAndTrafficCameraTests: XCTestCase {
    private func parse(_ json: String) throws -> [SpeedCamera] {
        try SpeedCameraService.parseOverpass(Data(json.utf8))
    }

    func testTollGantryIsACoverAllZoneWithNoLimit() throws {
        // A gantry node on the Verrazzano with the road's maxspeed and a direction on it: the
        // gantry enforces neither, so neither comes through.
        let cameras = try parse("""
        {"elements":[{"type":"node","id":7,"lat":40.6066,"lon":-74.0447,
          "tags":{"highway":"toll_gantry","name":"Verrazzano-Narrows Bridge","maxspeed":"50 mph","direction":"90"}}]}
        """)
        XCTAssertEqual(cameras.count, 1)
        let gantry = try XCTUnwrap(cameras.first)
        XCTAssertEqual(gantry.type, .tollGantry)
        XCTAssertTrue(gantry.isOmnidirectional)
        XCTAssertNil(gantry.maxSpeedKph)
        XCTAssertEqual(gantry.name, "Verrazzano-Narrows Bridge")
    }

    func testOneGantryMappedPerLaneIsOneToll() throws {
        // The real Verrazzano gantry nodes, plus a plaza 3 km away that must stay separate.
        let cameras = try parse("""
        {"elements":[
          {"type":"node","id":1934649422,"lat":40.6020839,"lon":-74.0635744,"tags":{"highway":"toll_gantry"}},
          {"type":"node","id":5037335662,"lat":40.602423,"lon":-74.062665,"tags":{"highway":"toll_gantry"}},
          {"type":"node","id":5621353068,"lat":40.6021539,"lon":-74.0627483,"tags":{"highway":"toll_gantry"}},
          {"type":"node","id":5995466184,"lat":40.6023608,"lon":-74.0626905,"tags":{"highway":"toll_gantry"}},
          {"type":"node","id":10566120938,"lat":40.6018819,"lon":-74.0636528,"tags":{"highway":"toll_gantry"}},
          {"type":"node","id":10566120939,"lat":40.60179,"lon":-74.0636543,"tags":{"highway":"toll_gantry"}},
          {"type":"node","id":10566120940,"lat":40.6017327,"lon":-74.0637003,"tags":{"highway":"toll_gantry","name":"Verrazzano"}},
          {"type":"node","id":3,"lat":40.63,"lon":-74.06,"tags":{"highway":"toll_gantry"}}
        ]}
        """)
        XCTAssertEqual(cameras.count, 2)
        XCTAssertEqual(cameras.first { $0.coordinate.latitude < 40.61 }?.name, "Verrazzano")
    }

    func testTollBoothNodeAndWay() throws {
        let cameras = try parse("""
        {"elements":[
          {"type":"node","id":8,"lat":40.80,"lon":-73.92,"tags":{"barrier":"toll_booth"}},
          {"type":"way","id":8,"center":{"lat":40.81,"lon":-73.93},"tags":{"barrier":"toll_booth","name":"Plaza"}}
        ]}
        """)
        XCTAssertEqual(cameras.map(\.type), [.tollBooth, .tollBooth])
        // Node 8 and way 8 are different things and must not collapse into one marker.
        XCTAssertEqual(Set(cameras.map(\.id)).count, 2)
        XCTAssertEqual(cameras.last?.name, "Plaza")
    }

    func testTollEnforcementRelationDevice() throws {
        let cameras = try parse("""
        {"elements":[
          {"type":"relation","id":1,"tags":{"type":"enforcement","enforcement":"toll"},
           "members":[{"type":"node","ref":9,"role":"device"}]},
          {"type":"node","id":9,"lat":40.7,"lon":-73.9,"tags":{}}
        ]}
        """)
        XCTAssertEqual(cameras.map(\.type), [.tollGantry])
    }

    func testNYCListKeepsOnlyOnlineCamerasWithPictures() throws {
        let json = """
        [{"id":"1b3248f9-f26e-4f36-943f-b7a7731595fb","name":"QBB @ Crescent St","latitude":40.750889,"longitude":-73.940613,
          "isOnline":"true","imageUrl":"https://webcams.nyctmc.org/api/cameras/1b3248f9-f26e-4f36-943f-b7a7731595fb/image"},
         {"id":"8afc5cd6-f735-47e8-bd57-6e6d3b81b442","name":"Offline","latitude":40.71,"longitude":-73.96,
          "isOnline":"false","imageUrl":"https://webcams.nyctmc.org/x"},
         {"id":"not-a-uuid","name":"Bad","latitude":40.71,"longitude":-73.96,"isOnline":"true","imageUrl":"https://x"},
         {"id":"09afb231-ef10-470f-bf54-0f44fc2dc18f","name":"Plain http","latitude":40.8,"longitude":-73.8,
          "isOnline":"true","imageUrl":"http://insecure.example/x"}]
        """
        let cameras = try SpeedCameraService.parseNYCTrafficCameras(Data(json.utf8))
        XCTAssertEqual(cameras.count, 1)
        XCTAssertEqual(cameras.first?.type, .trafficCamera)
        XCTAssertEqual(cameras.first?.name, "QBB @ Crescent St")
        XCTAssertNotNil(cameras.first?.liveImageURL)
    }

    func testTrafficCameraNeverAlertsButATollDoes() {
        let here = CLLocationCoordinate2D(latitude: 40.75, longitude: -73.94)
        // Heading due north at 20 m/s, 150 m short of both.
        let ahead = RadarGeometry.destination(from: here, bearingDegrees: 0, distanceMeters: 150)
        let fix = CLLocation(coordinate: here, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                             course: 0, speed: 20, timestamp: Date())
        func camera(_ type: SpeedCamera.CameraType) -> SpeedCamera {
            SpeedCamera(id: UUID(), coordinate: ahead, headingDegrees: 0, beamAngle: 360,
                        rangeMeters: type.defaultRangeMeters, type: type)
        }
        XCTAssertNil(SpeedCameraAlertEvaluator.evaluate(location: fix, cameras: [camera(.trafficCamera)]))
        let toll = SpeedCameraAlertEvaluator.evaluate(location: fix, cameras: [camera(.trafficCamera), camera(.tollGantry)])
        XCTAssertEqual(toll?.camera.type, .tollGantry)
        XCTAssertEqual(toll?.level, .approaching)
        XCTAssertEqual(toll?.isOverLimit, false)
        XCTAssertEqual(toll.map { CameraAlertCenter.spokenWarning(for: $0.camera.type) }, "Toll ahead")
    }

    func testAreaContainsItsThreeByThreeBlock() {
        let key = SpeedCameraService.tileKey(for: CLLocationCoordinate2D(latitude: 40.75, longitude: -73.94))
        XCTAssertTrue(SpeedCameraService.areaContains(key, CLLocationCoordinate2D(latitude: 40.765, longitude: -73.925)))
        XCTAssertFalse(SpeedCameraService.areaContains(key, CLLocationCoordinate2D(latitude: 40.85, longitude: -73.94)))
    }
}

final class OfficialCameraTests: XCTestCase {
    /// DC's rows: a speed camera's beam points back at the traffic it enforces, stop signs have
    /// no marker yet, and an OSM camera of the same kind on the same spot gives way.
    func testOfficialRowsBecomeCameras() throws {
        let json = """
        [{"id":"dc:1","kind":"speed","lat":38.9,"lon":-77.0,"bearing":0,"mph":25,"name":"Wisconsin Ave N/B"},
         {"id":"dc:2","kind":"red_light","lat":38.91,"lon":-77.01,"bearing":null,"mph":null,"name":null},
         {"id":"dc:3","kind":"stop_sign","lat":38.92,"lon":-77.02,"bearing":90,"mph":null,"name":null}]
        """
        let cameras = try XCTUnwrap(SpeedCameraService.parseOfficial(Data(json.utf8)))
        XCTAssertEqual(cameras.count, 2)
        XCTAssertEqual(cameras[0].type, .fixedRadar)
        XCTAssertEqual(cameras[0].headingDegrees, 180)
        XCTAssertEqual(cameras[0].maxSpeedKph, 40)
        XCTAssertEqual(cameras[1].beamAngle, 360)
        XCTAssertEqual(cameras[0].id, SpeedCameraService.stableID(officialID: "dc:1"))
        XCTAssertNotEqual(cameras[0].id, cameras[1].id)

        let osm = SpeedCamera(id: UUID(), coordinate: .init(latitude: 38.90005, longitude: -77.0), headingDegrees: 0,
                              beamAngle: 360, rangeMeters: 100, type: .fixedRadar)
        let far = SpeedCamera(id: UUID(), coordinate: .init(latitude: 38.95, longitude: -77.0), headingDegrees: 0,
                              beamAngle: 360, rangeMeters: 100, type: .fixedRadar)
        let merged = SpeedCameraService.addingOfficial(cameras, to: [osm, far])
        XCTAssertEqual(merged.count, 3)
        XCTAssertFalse(merged.contains { $0.id == osm.id })
        XCTAssertNil(SpeedCameraService.parseOfficial(Data("{}".utf8)))
    }
}

final class OfficialCameraMergeTests: XCTestCase {
    private func camera(_ lat: Double, heading: Double?, type: SpeedCamera.CameraType = .redLight) -> SpeedCamera {
        SpeedCamera(id: UUID(), coordinate: .init(latitude: lat, longitude: -77.0), headingDegrees: heading ?? 0,
                    beamAngle: heading == nil ? 360 : 60, rangeMeters: 60, type: type)
    }

    /// Opposite approaches of one junction are two cameras, not one.
    func testOppositeApproachesAreBothKept() {
        let osm = camera(38.9, heading: 0)
        let agency = camera(38.90005, heading: 180)
        XCTAssertEqual(SpeedCameraService.addingOfficial([agency], to: [osm]).count, 2)
    }

    /// The same approach is one camera, the agency's.
    func testSameApproachKeepsTheAgencyCamera() {
        let osm = camera(38.9, heading: 10)
        let agency = camera(38.90005, heading: 0)
        XCTAssertEqual(SpeedCameraService.addingOfficial([agency], to: [osm]).map(\.id), [agency.id])
    }

    /// An agency row with no direction never turns a directional OSM alert into an all-round one.
    func testDirectionlessAgencyRowKeepsTheDirectionalOSMCamera() {
        let osm = camera(38.9, heading: 90)
        let agency = camera(38.90005, heading: nil)
        XCTAssertEqual(SpeedCameraService.addingOfficial([agency], to: [osm]).map(\.id), [osm.id])
    }

    /// A directional agency row covers the spot: the all-round agency row beside it is dropped.
    func testDirectionalAgencyRowWinsOverADirectionlessOne() {
        let osm = camera(38.9, heading: 0)
        let directional = camera(38.90003, heading: 5)
        let roundAbout = camera(38.90005, heading: nil)
        XCTAssertEqual(SpeedCameraService.addingOfficial([directional, roundAbout], to: [osm]).map(\.id), [directional.id])
    }

    // MARK: A camera for both the light and speed, beside a list with one of them

    /// As a held area draws them: OpenStreetMap's camera and the city's record.
    private func held(_ mapped: [SpeedCamera], city: [SpeedCamera]) -> [SpeedCamera] {
        SpeedCameraService.combined(reports: [], areas: [mapped], city: [city], traffic: [], trafficAreas: [], tollsAndTraffic: true)
    }

    private func device(_ type: SpeedCamera.CameraType, north metres: Double = 0, heading: Double?, kph: Int? = nil) -> SpeedCamera {
        var camera = SpeedCamera(id: UUID(), coordinate: .init(latitude: 38.9 + metres / 111_195, longitude: -77.0), headingDegrees: heading ?? 0,
                                 beamAngle: heading == nil ? 360 : type.defaultBeamAngle, rangeMeters: type.defaultRangeMeters, type: type, maxSpeedKph: kph)
        camera.watchesNamedTraffic = heading != nil
        return camera
    }

    func testACombinedCameraKeepsBothKindsBesideASingleKindRecord() throws {
        let both = device(.redLightSpeed, heading: 180, kph: 40)
        for (known, limit, shown) in [(SpeedCamera.CameraType.fixedRadar, 50, 50), (.fixedRadar, nil, 40), (.redLight, nil, 40)] as [(SpeedCamera.CameraType, Int?, Int)] {
            let record = device(known, north: 30, heading: 170, kph: limit)
            // Mapped with a direction, and without.
            for mapped in [both, device(.redLightSpeed, heading: nil, kph: 40)] {
                let got = held([mapped], city: [record])
                XCTAssertEqual(got.map(\.id), [record.id])
                let camera = try XCTUnwrap(got.first)
                XCTAssertEqual(camera.type, .redLightSpeed)
                XCTAssertEqual(camera.maxSpeedKph, shown, "the city's own limit first")
                XCTAssertEqual(camera.headingDegrees, 170)
                XCTAssertFalse(camera.isOmnidirectional)
                XCTAssertTrue(camera.watchesNamedTraffic)
                XCTAssertGreaterThanOrEqual(camera.rangeMeters, record.rangeMeters)
            }
            // The other way round: the city has the combined one, OpenStreetMap the single.
            let mapped = device(known, heading: 180, kph: known == .redLight ? nil : 40)
            let official = held([mapped], city: [device(.redLightSpeed, north: 30, heading: 170)])
            XCTAssertEqual(official.map(\.type), [.redLightSpeed])
            XCTAssertEqual(official.first?.maxSpeedKph, mapped.maxSpeedKph)
            // With no direction it gives way to the mapped one, which takes its other kind and the limit.
            let kept = held([mapped], city: [device(.redLightSpeed, north: 30, heading: nil, kph: 60)])
            XCTAssertEqual(kept.map(\.id), [mapped.id])
            XCTAssertEqual(kept.first?.type, .redLightSpeed)
            XCTAssertEqual(kept.first?.maxSpeedKph, mapped.maxSpeedKph ?? 60)
            XCTAssertEqual(kept.first?.headingDegrees, 180)
        }
        // Both records listed: nothing to add.
        let records = [device(.fixedRadar, north: 10, heading: 180, kph: 50), device(.redLight, north: 10, heading: 180)]
        XCTAssertEqual(held([both], city: records).map(\.type), [.fixedRadar, .redLight])
    }

    func testACombinedCameraDoesntReachOtherApproaches() {
        let both = device(.redLightSpeed, heading: 180, kph: 40)
        // The opposite approach's record is another camera: neither changes.
        let opposite = device(.fixedRadar, north: 10, heading: 0, kph: 50)
        let apart = held([both], city: [opposite])
        XCTAssertEqual(apart.map(\.type), [.redLightSpeed, .fixedRadar])
        XCTAssertEqual(apart.map(\.maxSpeedKph), [40, 50])
        // Records for two approaches and a mapped camera that names none: whose light it watches isn't known,
        // so it stays for the light alone and neither record claims it.
        let around = device(.redLightSpeed, heading: nil, kph: 40)
        let two = held([around], city: [device(.fixedRadar, north: 10, heading: 0), device(.fixedRadar, north: 12, heading: 180)])
        XCTAssertEqual(two.map(\.type), [.fixedRadar, .fixedRadar, .redLight])
        XCTAssertEqual(two.map(\.maxSpeedKph), [nil, nil, nil])
        XCTAssertEqual(two.last?.id, around.id)
        // Two records for one approach: the nearer takes it.
        let near = device(.fixedRadar, north: 10, heading: 180), far = device(.fixedRadar, north: 50, heading: 180)
        XCTAssertEqual(held([both], city: [far, near]).map(\.type), [.fixedRadar, .redLightSpeed])
        // A speed site down the block isn't at the light: the light stays where it is.
        let block = held([both], city: [device(.fixedRadar, north: 100, heading: 180, kph: 50)])
        XCTAssertEqual(block.map(\.type), [.fixedRadar, .redLight])
        XCTAssertEqual(block.last?.coordinate.latitude, both.coordinate.latitude)
        XCTAssertEqual(block.last?.headingDegrees, 180)
    }

    /// The mapped camera for both gives way to the city's record, which itself gives way to a mapped one
    /// that says its direction: what the first knows goes to the last.
    func testAKindSurvivesAChainOfThreeRecords() throws {
        for (known, lost) in [(SpeedCamera.CameraType.fixedRadar, SpeedCamera.CameraType.redLight), (.redLight, .fixedRadar)] {
            let both = device(.redLightSpeed, heading: nil, kph: 40), single = device(known, heading: 180)
            let record = device(known, heading: nil)
            for mapped in [[both, single], [single, both]] {
                let got = held(mapped, city: [record])
                XCTAssertEqual(got.map(\.id), [single.id])
                let camera = try XCTUnwrap(got.first)
                XCTAssertEqual(camera.type, .redLightSpeed, "kept \(lost)")
                XCTAssertEqual(camera.maxSpeedKph, 40)
                XCTAssertEqual(camera.headingDegrees, 180)
                XCTAssertFalse(camera.isOmnidirectional)
            }
            // Two approaches at the end of it: the other kind stays by itself, claimed by neither.
            let opposite = device(known, north: 5, heading: 0)
            for mapped in [[both, single, opposite], [opposite, single, both], [single, both, opposite]] {
                let got = held(mapped, city: [record])
                XCTAssertEqual(got.filter { $0.type == known }.count, 2)
                XCTAssertEqual(got.filter { $0.type == lost }.map(\.id), [both.id])
                XCTAssertEqual(got.count, 3)
            }
            // A second record, with a direction, covers the first.
            let sure = device(known, north: 8, heading: 175)
            for mapped in [[both, single], [single, both]] {
                for city in [[record, sure], [sure, record]] {
                    let got = held(mapped, city: city)
                    XCTAssertEqual(got.map(\.id), [sure.id])
                    XCTAssertEqual(got.map(\.type), [.redLightSpeed])
                }
            }
        }
        // The end of the chain is down the block: the light stays at its own corner.
        let both = device(.redLightSpeed, heading: nil, kph: 40), far = device(.fixedRadar, north: 100, heading: 180)
        for mapped in [[both, far], [far, both]] {
            let got = held(mapped, city: [device(.fixedRadar, north: 50, heading: nil)])
            XCTAssertEqual(Set(got.map(\.id)), [both.id, far.id])
            XCTAssertEqual(got.first { $0.id == both.id }?.type, .redLight)
        }
    }

    /// The city's record with no direction gives way to the light on this approach and to the radar on the
    /// opposite one: that radar doesn't stand for this approach's speed.
    func testAnotherApproachsCameraDoesntStandForThisOne() throws {
        for (light, radar) in [(SpeedCamera.CameraType.redLight, SpeedCamera.CameraType.fixedRadar), (.fixedRadar, .redLight)] {
            let both = device(.redLightSpeed, heading: 180, kph: 40), opposite = device(radar, heading: 0)
            let around = device(radar, heading: nil), record = device(light, heading: 180)
            for mapped in [[both, opposite], [opposite, both]] {
                for city in [[around, record], [record, around]] {
                    let got = held(mapped, city: city)
                    XCTAssertEqual(got.count, 2)
                    let here = try XCTUnwrap(got.first { $0.headingDegrees == 180 }), there = try XCTUnwrap(got.first { $0.headingDegrees == 0 })
                    XCTAssertEqual(here.id, record.id)
                    XCTAssertEqual(here.type, .redLightSpeed)
                    XCTAssertEqual(here.maxSpeedKph, 40)
                    XCTAssertEqual(there.id, opposite.id)
                    XCTAssertEqual(there.type, radar, "only what it was")
                    XCTAssertNil(there.maxSpeedKph)
                    XCTAssertFalse(got.contains(where: \.isOmnidirectional))
                }
            }
        }
    }

    func testStableIDIsStable() {
        XCTAssertEqual(SpeedCameraService.stableID(officialID: "dc:1"), SpeedCameraService.stableID(officialID: "dc:1"))
        XCTAssertNotEqual(SpeedCameraService.stableID(officialID: "dc:1"), SpeedCameraService.stableID(officialID: "dc:2"))
    }
}

final class OfficialCameraPublishTests: XCTestCase {
    /// Overlapping areas: an OSM camera held by one and the agency's copy by the other are one marker.
    func testOverlappingAreasMergeAgencyAndOSMCopies() {
        let osm = SpeedCamera(id: UUID(), coordinate: .init(latitude: 38.9, longitude: -77.0), headingDegrees: 0,
                              beamAngle: 60, rangeMeters: 60, type: .redLight)
        let agency = SpeedCamera(id: UUID(), coordinate: .init(latitude: 38.90003, longitude: -77.0), headingDegrees: 5,
                                 beamAngle: 60, rangeMeters: 60, type: .redLight)
        let shown = SpeedCameraService.combined(reports: [], areas: [[osm], []], official: [[], [agency]],
                                                traffic: [], trafficAreas: [], tollsAndTraffic: true)
        XCTAssertEqual(shown.map(\.id), [agency.id])
    }

    /// A 200 whose remark says the query failed is a miss, not an empty area.
    func testOverpassErrorRemarkIsAMiss() {
        let data = Data(#"{"elements":[],"remark":"runtime error: Query timed out"}"#.utf8)
        XCTAssertThrowsError(try SpeedCameraService.parseOverpass(data))
        XCTAssertNoThrow(try SpeedCameraService.parseOverpass(Data(#"{"elements":[]}"#.utf8)))
    }
}
