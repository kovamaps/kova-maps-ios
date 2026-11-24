import MapKit
import SwiftUI
import XCTest
@testable import Waypoint

@MainActor
final class MapboxCameraBridgeTests: XCTestCase {
    func testNavigationDistancesSurviveCameraRoundTrip() {
        // A camera callback must not change the next follow/recenter command's scale.
        for latitude in [0.0, 40.7128, -60.0, 80.0] {
            for height in [390.0, 852.0, 1024.0] {
                for distance in [150.0, 350.0, 1_100.0, 6_000.0, 22_000.0] {
                    let zoom = MapboxCameraBridge.zoom(distance: distance, latitude: latitude, height: height)
                    XCTAssertEqual(MapboxCameraBridge.distance(zoom: zoom, latitude: latitude, height: height),
                                   distance, accuracy: 0.001)
                }
            }
        }
    }

    func testDoublingDistanceZoomsOutOneLevel() {
        let near = MapboxCameraBridge.zoom(distance: 500, latitude: 40.7, height: 852)
        let far = MapboxCameraBridge.zoom(distance: 1000, latitude: 40.7, height: 852)
        XCTAssertEqual(near - far, 1, accuracy: 0.0001)
    }

    func testCameraPreservesCenterPitchAndHeading() throws {
        let camera = MapCamera(centerCoordinate: .init(latitude: 40.7, longitude: -74),
                               distance: 500, heading: 370, pitch: 55)
        let options = MapboxCameraBridge.options(camera, height: 852)
        XCTAssertEqual(try XCTUnwrap(options.center).latitude, 40.7, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(options.center).longitude, -74, accuracy: 0.0001)
        // Explicit zero padding clears the previous navigation camera in Mapbox.
        XCTAssertEqual(options.padding, .zero)
        XCTAssertEqual(options.bearing, 370)
        XCTAssertEqual(options.pitch, 55)
    }

    func testPolarCoordinatesAndUnlaidOutViewsProduceFiniteZoom() {
        for latitude in [-90.0, 90.0] {
            let zoom = MapboxCameraBridge.zoom(distance: 0, latitude: latitude, height: 0)
            XCTAssertTrue(zoom.isFinite)
            XCTAssertTrue((0...22).contains(zoom))
        }
    }
}
