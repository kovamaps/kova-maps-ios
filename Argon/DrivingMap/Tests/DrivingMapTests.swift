import Testing
import Foundation
import CoreLocation
@testable import DrivingMapFeature

@Suite("Driving Map Geometry, Alert Engine, Overpass & Camera Controller Tests")
struct DrivingMapTests {

    @Test("ConeGeometry creates closed sector with accurate radius and boundary bearings")
    func sectorGeometryAccuracy() {
        let origin = CLLocationCoordinate2D(latitude: 40.7580, longitude: -74.0020)
        let bearing: Double = 90.0
        let spread: Double = 60.0
        let radius: Double = 85.0
        let steps = 16

        let polygon = ConeGeometry.sectorCoordinates(
            origin: origin,
            bearingDegrees: bearing,
            spreadDegrees: spread,
            radiusMeters: radius,
            steps: steps
        )

        // 1. First and last points must equal origin
        #expect(polygon.count == steps + 3)
        #expect(abs(polygon.first!.latitude - origin.latitude) < 1e-9)
        #expect(abs(polygon.first!.longitude - origin.longitude) < 1e-9)
        #expect(abs(polygon.last!.latitude - origin.latitude) < 1e-9)
        #expect(abs(polygon.last!.longitude - origin.longitude) < 1e-9)

        // 2. Every arc point is at radiusMeters within 0.25m tolerance
        let arcPoints = Array(polygon.dropFirst().dropLast())
        for point in arcPoints {
            let dist = ConeGeometry.distanceMeters(from: origin, to: point)
            #expect(abs(dist - radius) < 0.25)
        }

        // 3. Bearing endpoints match heading ± beamAngle/2
        let firstArcBearing = ConeGeometry.initialBearingDegrees(from: origin, to: arcPoints.first!)
        let lastArcBearing = ConeGeometry.initialBearingDegrees(from: origin, to: arcPoints.last!)
        #expect(abs(ConeGeometry.shortestAngleDifference(from: 60.0, to: firstArcBearing)) < 0.1)
        #expect(abs(ConeGeometry.shortestAngleDifference(from: 120.0, to: lastArcBearing)) < 0.1)
    }

    @Test("CameraAlertEngine distinguishes approaching, inside zone, and moving away")
    func alertEngineStates() {
        let cameraOrigin = CLLocationCoordinate2D(latitude: 40.7600, longitude: -74.0000)
        // Camera points South (180°) at northbound traffic (0°)
        let camera = SpeedCamera(
            coordinate: cameraOrigin,
            headingDegrees: 180.0,
            beamAngle: 50.0,
            rangeMeters: 80.0,
            type: .fixedRadar
        )

        // Case A: Driver is 150m South of camera, driving North (0°) -> Approaching
        let approachingCoord = ConeGeometry.destinationCoordinate(
            from: cameraOrigin,
            bearingDegrees: 180.0,
            distanceMeters: 150.0
        )
        let approachingAlert = CameraAlertEngine.evaluate(
            userCoordinate: approachingCoord,
            userHeadingDegrees: 0.0,
            camera: camera
        )
        #expect(approachingAlert.level == .approaching)

        // Case B: Driver is 45m South of camera, driving North (0°) -> Inside Zone
        let insideCoord = ConeGeometry.destinationCoordinate(
            from: cameraOrigin,
            bearingDegrees: 180.0,
            distanceMeters: 45.0
        )
        let insideAlert = CameraAlertEngine.evaluate(
            userCoordinate: insideCoord,
            userHeadingDegrees: 0.0,
            camera: camera
        )
        #expect(insideAlert.level == .insideZone)

        // Case C: Driver is at the exact same 45m spot, but driving South (180°, away from camera) -> None
        let movingAwayAlert = CameraAlertEngine.evaluate(
            userCoordinate: insideCoord,
            userHeadingDegrees: 180.0,
            camera: camera
        )
        #expect(movingAwayAlert.level == .none)
    }

    @Test("Overpass JSON parser handles explicit directions, cardinal strings, and missing direction tags")
    func overpassParsing() throws {
        let sampleJSON = """
        {
          "elements": [
            {
              "id": 1001,
              "lat": 40.7500,
              "lon": -73.9900,
              "tags": {
                "highway": "speed_camera",
                "direction": "225",
                "maxspeed": "35 mph"
              }
            },
            {
              "id": 1002,
              "lat": 40.7510,
              "lon": -73.9910,
              "tags": {
                "enforcement": "traffic_signals",
                "camera:direction": "NE"
              }
            },
            {
              "id": 1003,
              "lat": 40.7520,
              "lon": -73.9920,
              "tags": {
                "enforcement": "average_speed"
              }
            }
          ]
        }
        """.data(using: .utf8)!

        let cameras = try SpeedCameraService.parseOverpassJSON(sampleJSON)
        #expect(cameras.count == 3)

        // Element 1001: numeric direction & mph conversion
        #expect(cameras[0].headingDegrees == 225.0)
        #expect(cameras[0].type == .fixedRadar)
        #expect(cameras[0].maxspeedKph == 56)

        // Element 1002: cardinal direction NE -> 45°
        #expect(cameras[1].headingDegrees == 45.0)
        #expect(cameras[1].type == .redLight)

        // Element 1003: missing direction tag -> sensible default 0.0°
        #expect(cameras[2].headingDegrees == 0.0)
        #expect(cameras[2].type == .averageSpeed)
    }

    @MainActor
    @Test("MapCameraController toggles between 3D (60°) and 2D (0°) pitch")
    func pitchToggle() {
        let controller = MapCameraController()
        #expect(controller.is3DPitchEnabled == true)
        #expect(controller.currentPitchDegrees == 60.0)

        controller.togglePitch(userLocation: nil, userHeading: 45.0)
        #expect(controller.is3DPitchEnabled == false)
        #expect(controller.currentPitchDegrees == 0.0)

        controller.togglePitch(userLocation: nil, userHeading: 45.0)
        #expect(controller.is3DPitchEnabled == true)
        #expect(controller.currentPitchDegrees == 60.0)
    }
}
