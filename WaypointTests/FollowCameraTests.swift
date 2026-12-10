import CoreLocation
import MapKit
import XCTest
@testable import Waypoint

/// The navigation camera is the screen someone actually drives off, so the three things it has to
/// get right — point the way you're going, sit you low enough to see the road ahead, and pull back
/// as you speed up — are pinned down here rather than judged by eye.
@MainActor
final class FollowCameraTests: XCTestCase {
    func testApproachingTurnTightensCameraWithoutExceedingCruisingZoom() {
        let cruise = MapViewModel.followDistance(forSpeed: 30)
        XCTAssertEqual(MapViewModel.followDistance(forSpeed: 30, distanceToManeuver: 500), cruise)
        XCTAssertEqual(MapViewModel.followDistance(forSpeed: 30, distanceToManeuver: 0), 350)
        var previous = 350.0
        for metres in stride(from: 0.0, through: 300.0, by: 10) {
            let distance = MapViewModel.followDistance(forSpeed: 30, distanceToManeuver: metres)
            XCTAssertGreaterThanOrEqual(distance, previous)
            XCTAssertLessThanOrEqual(distance, cruise)
            previous = distance
        }
    }

    /// In town the map goes overhead 0.3 miles out and pulls back to show the turn, then closes
    /// in on it, as Apple's does.
    func testInTownTheMapPullsBackToShowTheTurnThenClosesIn() {
        let town = 10.0
        let cruise = MapViewModel.followDistance(forSpeed: town)
        XCTAssertEqual(MapViewModel.followDistance(forSpeed: town, distanceToManeuver: 600), cruise)
        let flat = MapViewModel.flatWithin(forSpeed: town)
        let atFlat = MapViewModel.followDistance(forSpeed: town, distanceToManeuver: flat)
        XCTAssertGreaterThan(atFlat, cruise)
        // Flat, the turn is on screen: about half the camera distance is ahead of the car.
        XCTAssertGreaterThan(atFlat * 0.5, flat)
        var previous = 350.0
        for metres in stride(from: 0.0, through: flat, by: 10) {
            let distance = MapViewModel.followDistance(forSpeed: town, distanceToManeuver: metres)
            XCTAssertGreaterThanOrEqual(distance, previous)
            previous = distance
        }
        XCTAssertEqual(MapViewModel.followDistance(forSpeed: town, distanceToManeuver: 20), 350)
    }

    func testInvalidManeuverDistancePreservesSpeedFraming() {
        let cruise = MapViewModel.followDistance(forSpeed: 20)
        for distance in [-1.0, .infinity, .nan] {
            XCTAssertEqual(MapViewModel.followDistance(forSpeed: 20, distanceToManeuver: distance), cruise)
        }
    }

    func testWalkingFramingIsCloserThanTransitAndIndependentOfSpeed() throws {
        let model = MapViewModel()
        model.navigationUsesRoadCamera = false
        model.followUser(at: brooklyn, heading: 90, speed: 20)
        let transitDistance = try XCTUnwrap(model.cameraPosition.camera).distance
        model.navigationIsWalking = true
        for speed in [-1.0, 0, 2, 20] {
            model.followUser(at: brooklyn, heading: 90, speed: speed)
            let camera = try XCTUnwrap(model.cameraPosition.camera)
            XCTAssertEqual(camera.distance, 300, accuracy: 1)
            XCTAssertEqual(camera.pitch, 0)
            XCTAssertLessThan(camera.distance, transitDistance)
        }
    }

    func testPedestrianCameraStaysFlat() throws {
        let model = MapViewModel()
        model.navigationUsesRoadCamera = false
        model.followUser(at: CLLocation(latitude: 40.7, longitude: -73.9), heading: 90, speed: 2)
        XCTAssertEqual(try XCTUnwrap(model.cameraPosition.camera).pitch, 0)
    }
    private let brooklyn = CLLocation(latitude: 40.7000, longitude: -73.9500)

    func testTurnsTheMapToPointTheWayYouAreGoing() throws {
        let model = MapViewModel()
        model.followUser(at: brooklyn, heading: 90, speed: 10)

        let camera = try XCTUnwrap(model.cameraPosition.camera)
        XCTAssertEqual(camera.heading, 90, accuracy: 0.5)
        XCTAssertGreaterThan(camera.pitch, 1, "a driving camera is tilted, not flat")
    }

    /// The dot belongs low on the screen with the road ahead above it, which is done by centring
    /// the camera up the road rather than on the car.
    func testPlacesTheDriverBelowTheCentreOfTheMap() throws {
        let model = MapViewModel()
        model.followUser(at: brooklyn, heading: 0, speed: 10)

        let camera = try XCTUnwrap(model.cameraPosition.camera)
        // Heading north, so the centre should be north of the driver and on the same meridian.
        XCTAssertGreaterThan(camera.centerCoordinate.latitude, brooklyn.coordinate.latitude)
        XCTAssertEqual(camera.centerCoordinate.longitude, brooklyn.coordinate.longitude, accuracy: 0.0005)

        let offset = brooklyn.distance(
            from: CLLocation(
                latitude: camera.centerCoordinate.latitude,
                longitude: camera.centerCoordinate.longitude
            )
        )
        XCTAssertEqual(offset, camera.distance * MapViewModel.lookAheadFraction, accuracy: 20)
        // Far enough forward to matter, not so far the dot leaves the screen.
        XCTAssertGreaterThan(offset, 30)
        XCTAssertLessThan(offset, camera.distance * 0.4)
    }

    func testOffsetFollowsTheDirectionOfTravel() throws {
        let model = MapViewModel()
        model.followUser(at: brooklyn, heading: 270, speed: 10)

        let camera = try XCTUnwrap(model.cameraPosition.camera)
        // Heading west, so the look-ahead should be west of the driver.
        XCTAssertLessThan(camera.centerCoordinate.longitude, brooklyn.coordinate.longitude)
        XCTAssertEqual(camera.centerCoordinate.latitude, brooklyn.coordinate.latitude, accuracy: 0.0005)
    }

    /// The compass escape hatch: stop spinning the map, but keep the tilt and the road ahead.
    func testNorthUpStopsTheMapSpinningWithoutRecentringTheDriver() throws {
        let model = MapViewModel()
        model.followUser(at: brooklyn, heading: 135, speed: 10, northUp: true)

        let camera = try XCTUnwrap(model.cameraPosition.camera)
        XCTAssertEqual(camera.heading, 0, accuracy: 0.5)
        XCTAssertGreaterThan(camera.pitch, 1)
        // Still offset up the road — north-up is about rotation, not about burying the driver in
        // the middle of the screen.
        XCTAssertGreaterThan(
            brooklyn.distance(
                from: CLLocation(
                    latitude: camera.centerCoordinate.latitude,
                    longitude: camera.centerCoordinate.longitude
                )
            ),
            50
        )
    }

    func testPullsTheCameraBackAsSpeedRises() {
        let crawling = MapViewModel.followDistance(forSpeed: 2)
        let town = MapViewModel.followDistance(forSpeed: 10)
        let motorway = MapViewModel.followDistance(forSpeed: 30)

        XCTAssertLessThan(crawling, town)
        XCTAssertLessThan(town, motorway)
        XCTAssertEqual(crawling, 350, accuracy: 1, "a standstill shouldn't zoom further in than the floor")
        XCTAssertEqual(motorway, 1_100, accuracy: 1)
    }

    /// A stationary phone reports a speed of -1, which must not be read as "very slow" or, worse,
    /// pushed through the interpolation as a negative.
    func testIgnoresAnInvalidSpeedReading() {
        XCTAssertEqual(MapViewModel.followDistance(forSpeed: -1), 350, accuracy: 1)
    }

    func testProjectsACoordinateAlongABearing() {
        let north = MapViewModel.coordinate(from: brooklyn.coordinate, bearing: 0, metres: 500)
        let measured = brooklyn.distance(
            from: CLLocation(latitude: north.latitude, longitude: north.longitude)
        )

        XCTAssertEqual(measured, 500, accuracy: 5)
        XCTAssertGreaterThan(north.latitude, brooklyn.coordinate.latitude)
    }

    /// Tilted on the open road, flat and overhead for the turn itself, as Apple Maps drives.
    func testFlattensForTheTurnAndTiltsBackAfterIt() {
        XCTAssertEqual(MapViewModel.followPitch(distanceToManeuver: nil), MapViewModel.tiltedPitch)
        XCTAssertEqual(MapViewModel.followPitch(distanceToManeuver: 800), MapViewModel.tiltedPitch)
        for speed in [0.0, 10, 20, 30] {
            XCTAssertEqual(MapViewModel.followPitch(distanceToManeuver: MapViewModel.tiltedBeyond(forSpeed: speed), speed: speed), MapViewModel.tiltedPitch)
            XCTAssertEqual(MapViewModel.followPitch(distanceToManeuver: MapViewModel.flatWithin(forSpeed: speed), speed: speed), 0)
            XCTAssertEqual(MapViewModel.followPitch(distanceToManeuver: 12, speed: speed), 0)
            var last: CGFloat = -1
            for metres in stride(from: 0.0, through: 600, by: 10) {
                let pitch = MapViewModel.followPitch(distanceToManeuver: metres, speed: speed)
                XCTAssertGreaterThanOrEqual(pitch, last, "the tilt only rises as the turn gets further away")
                last = pitch
            }
        }
    }

    /// About 0.3 miles in town; much closer on a fast road, where a slip road reads better tilted.
    func testTownGoesOverheadEarlierThanTheMotorway() {
        XCTAssertEqual(MapViewModel.tiltedBeyond(forSpeed: 8), 480)
        XCTAssertEqual(MapViewModel.tiltedBeyond(forSpeed: 31), 230)
        XCTAssertEqual(MapViewModel.tiltedBeyond(forSpeed: .nan), 480)
        XCTAssertEqual(MapViewModel.followPitch(distanceToManeuver: 300, speed: 8), 0)
        XCTAssertEqual(MapViewModel.followPitch(distanceToManeuver: 300, speed: 31), MapViewModel.tiltedPitch)
    }

    func testOnlyTheRoadCameraTilts() throws {
        let model = MapViewModel()
        model.navigationUsesRoadCamera = false
        model.followUser(at: brooklyn, heading: 0, speed: 1, distanceToManeuver: 900)
        XCTAssertEqual(try XCTUnwrap(model.cameraPosition.camera).pitch, 0)
    }
}
