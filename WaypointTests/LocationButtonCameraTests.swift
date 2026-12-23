import CoreLocation
import MapKit
import SwiftUI
import XCTest
@testable import Waypoint

/// What the location button is allowed to change about the camera, and what it must leave alone.
/// Apple's button answers "where am I" — it moves the map to you. It is not a zoom control and
/// it is not a 2D/3D control, so the zoom and the tilt you chose have to survive every tap and
/// every fix that arrives while it's following.
@MainActor
final class LocationButtonCameraTests: XCTestCase {

    private let here = CLLocation(latitude: 40.6782, longitude: -73.9442)

    /// A tilted, zoomed-in camera the user set by hand.
    private func tiltedCamera() -> MapCamera {
        MapCamera(centerCoordinate: CLLocationCoordinate2D(latitude: 40.6, longitude: -73.9),
                  distance: 800, heading: 0, pitch: 55)
    }

    func testFirstTapKeepsTheZoomAndTiltYouWereAlreadyAt() {
        let viewModel = MapViewModel()
        viewModel.recenterOnUser(camera: tiltedCamera(), location: here)

        let camera = viewModel.cameraPosition.camera
        XCTAssertEqual(camera?.distance ?? 0, 800, accuracy: 1, "Recentring is not a zoom control")
        XCTAssertEqual(camera?.pitch ?? 0, 55, accuracy: 0.5, "Recentring is not a 2D/3D control")
    }

    /// The regression that made the button look broken in 3D: the tap itself kept the tilt, and
    /// then the next GPS fix — one second later — flattened the map.
    func testFollowingKeepsTheTiltFixAfterFix() {
        let viewModel = MapViewModel()
        var camera = tiltedCamera()

        for _ in 0..<3 {
            viewModel.recenterKeepingZoom(on: here, camera: camera)
            camera = try! XCTUnwrap(viewModel.cameraPosition.camera)
            XCTAssertEqual(camera.pitch, 55, accuracy: 0.5, "A fix must not flatten the map")
            XCTAssertEqual(camera.distance, 800, accuracy: 1, "A fix must not rescale the map")
        }
    }

    func testCompassModeKeepsZoomAndTiltAndOnlyTurnsTheMap() {
        let viewModel = MapViewModel()
        viewModel.orientToHeading(at: here, heading: 90, camera: tiltedCamera())

        let camera = viewModel.cameraPosition.camera
        XCTAssertEqual(camera?.distance ?? 0, 800, accuracy: 1)
        XCTAssertEqual(camera?.pitch ?? 0, 55, accuracy: 0.5)
        XCTAssertEqual(camera?.heading ?? 0, 90, accuracy: 0.5, "Facing east should point east up")
    }

    func testLeavingCompassModeKeepsZoomAndTilt() {
        let viewModel = MapViewModel()
        let rotated = MapCamera(centerCoordinate: here.coordinate, distance: 800, heading: 90, pitch: 55)
        viewModel.straightenToNorth(at: here, camera: rotated)

        let camera = viewModel.cameraPosition.camera
        XCTAssertEqual(camera?.distance ?? 0, 800, accuracy: 1)
        XCTAssertEqual(camera?.pitch ?? 0, 55, accuracy: 0.5)
    }

    /// Staring at the whole eastern seaboard, "where am I" should pick a useful zoom rather than
    /// faithfully preserving one that answers nothing.
    func testAnUselessZoomIsReplacedRatherThanPreserved() {
        let viewModel = MapViewModel()
        let continent = MapCamera(centerCoordinate: here.coordinate, distance: 3_000_000, heading: 0, pitch: 0)
        viewModel.recenterOnUser(camera: continent, location: here)

        let distance = viewModel.cameraPosition.camera?.distance ?? 0
        XCTAssertLessThan(distance, 10_000, "Should drop to something you can navigate by")
    }
}

// MARK: Centring in the exposed map

extension LocationButtonCameraTests {

    private func insetViewModel() -> MapViewModel {
        let viewModel = MapViewModel()
        // A sheet over the bottom 47% of the screen.
        viewModel.bottomInsetFraction = 0.47
        return viewModel
    }

    /// Half the covered height, because moving the camera centre down by h moves the user up by h:
    /// the window shows 2 tan(22.5°) of the camera's distance, top to bottom.
    private var expectedOffsetMetres: Double { 0.47 / 2 * 2 * tan(Double.pi / 8) * tiltedCamera().distance }

    func testRecentringPutsTheUserAboveTheCameraCentreSoTheSheetDoesNotCoverThem() {
        let viewModel = insetViewModel()
        viewModel.recenterOnUser(camera: tiltedCamera(), location: here)

        let centre = try! XCTUnwrap(viewModel.cameraPosition.camera).centerCoordinate
        let metresSouth = CLLocation(latitude: centre.latitude, longitude: centre.longitude)
            .distance(from: here)
        XCTAssertEqual(metresSouth, expectedOffsetMetres, accuracy: expectedOffsetMetres * 0.02,
                       "Camera centre should sit below the user by half the covered height")
        XCTAssertLessThan(centre.latitude, here.coordinate.latitude,
                          "Below on a north-up map means south")
    }

    /// A trip ended over a long route's framing (81 km out) keeps its zoom out of the centring:
    /// the dot is a street or two up the screen, not 20 km north of it.
    func testCentringUsesTheZoomBeingAskedFor() {
        let viewModel = insetViewModel()
        let wide = MapCamera(centerCoordinate: here.coordinate, distance: 81_336, heading: 0, pitch: 0)
        viewModel.recenterOnUser(camera: wide, location: here)
        let camera = try! XCTUnwrap(viewModel.cameraPosition.camera)
        XCTAssertEqual(camera.distance, 1_200)
        XCTAssertLessThan(CLLocation(latitude: camera.centerCoordinate.latitude, longitude: camera.centerCoordinate.longitude)
            .distance(from: here), 300)
    }

    func testAtRestMeansNorthUpAtTheRestingTilt() {
        func camera(_ heading: Double, _ pitch: Double) -> MapCamera {
            MapCamera(centerCoordinate: here.coordinate, distance: 1_200, heading: heading, pitch: pitch)
        }
        XCTAssertTrue(MapViewModel.isAtRest(camera(360, 0), pitch: 0))
        XCTAssertTrue(MapViewModel.isAtRest(camera(0, 55), pitch: 55))
        XCTAssertFalse(MapViewModel.isAtRest(camera(353, 0), pitch: 0))
        XCTAssertFalse(MapViewModel.isAtRest(camera(0, 55), pitch: 0))
    }

    /// With no sheet in the way — during navigation — there's nothing to compensate for, and the
    /// camera should centre on the user exactly as before.
    func testNoSheetMeansNoOffset() {
        let viewModel = MapViewModel()
        viewModel.recenterOnUser(camera: tiltedCamera(), location: here)

        let centre = try! XCTUnwrap(viewModel.cameraPosition.camera).centerCoordinate
        XCTAssertEqual(centre.latitude, here.coordinate.latitude, accuracy: 0.00001)
        XCTAssertEqual(centre.longitude, here.coordinate.longitude, accuracy: 0.00001)
    }

    /// On a map turned to face east, "down the screen" is west, not south.
    func testTheOffsetFollowsTheMapsRotation() {
        let viewModel = insetViewModel()
        let facingEast = MapCamera(centerCoordinate: here.coordinate, distance: 800, heading: 90, pitch: 0)
        viewModel.orientToHeading(at: here, heading: 90, camera: facingEast)

        let centre = try! XCTUnwrap(viewModel.cameraPosition.camera).centerCoordinate
        XCTAssertLessThan(centre.longitude, here.coordinate.longitude,
                          "Facing east, the centre shifts west — behind the user")
        XCTAssertEqual(centre.latitude, here.coordinate.latitude, accuracy: 0.001,
                       "and barely moves in latitude at all")
    }
}
