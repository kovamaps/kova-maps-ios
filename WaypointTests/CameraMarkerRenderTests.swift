import CoreLocation
import SwiftUI
import XCTest
@testable import Waypoint

/// Renders every camera tile and both signal markers, so the design can be looked at without
/// driving to one. Writes a PNG only when KOVA_RENDER_DIR is set; otherwise just checks they draw.
@MainActor
final class CameraMarkerRenderTests: XCTestCase {
    func testEveryMarkerDraws() throws {
        let here = CLLocationCoordinate2D(latitude: 40.7, longitude: -73.9)
        func camera(_ type: SpeedCamera.CameraType) -> SpeedCamera {
            SpeedCamera(id: UUID(), coordinate: here, headingDegrees: 0, beamAngle: 360, rangeMeters: 50, type: type,
                        maxSpeedKph: type == .fixedRadar || type == .averageSpeed ? 40 : nil)
        }
        let row = VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 18) {
                ForEach(SpeedCamera.CameraType.allCases) { type in
                    CameraMarker(camera: camera(type))
                }
                TrafficSignalMarker(kind: .stop)
                TrafficSignalMarker(kind: .stop, isAllWay: true)
                TrafficSignalMarker(kind: .light)
            }
            // The camera being warned about: approaching, over the limit, and inside it.
            HStack(alignment: .top, spacing: 18) {
                let speed = camera(.fixedRadar), red = camera(.redLight), toll = camera(.tollGantry)
                CameraMarker(camera: speed, warning: SpeedCameraAlert(camera: speed, level: .approaching, distanceMeters: 320, isOverLimit: false))
                CameraMarker(camera: speed, warning: SpeedCameraAlert(camera: speed, level: .approaching, distanceMeters: 120, isOverLimit: true))
                CameraMarker(camera: red, warning: SpeedCameraAlert(camera: red, level: .approaching, distanceMeters: 2_000, isOverLimit: false))
                CameraMarker(camera: speed, warning: SpeedCameraAlert(camera: speed, level: .inZone, distanceMeters: 0, isOverLimit: false))
                CameraMarker(camera: toll, warning: SpeedCameraAlert(camera: toll, level: .approaching, distanceMeters: 600, isOverLimit: false))
                SpeedLimitSign(speedLimit: 25, unitLabel: "mph", isCameraWarning: true).fixedSize()
            }
        }
        .padding(20)
        .background(Color(white: 0.2))
        let renderer = ImageRenderer(content: row)
        renderer.scale = 3
        let image = try XCTUnwrap(renderer.uiImage)
        XCTAssertGreaterThan(image.size.width, 100)
        if let dir = ProcessInfo.processInfo.environment["KOVA_RENDER_DIR"] {
            try image.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("markers.png"))
        }
    }
}

@MainActor
final class CameraWarningWordingTests: XCTestCase {
    private let here = CLLocationCoordinate2D(latitude: 38.9, longitude: -77.03)

    func testPlainNamesNeverSayRadar() {
        for type in SpeedCamera.CameraType.allCases {
            XCTAssertFalse(type.plainName.localizedCaseInsensitiveContains("radar"), "\(type)")
            XCTAssertFalse(type.title.localizedCaseInsensitiveContains("radar"), "\(type)")
        }
        XCTAssertEqual(SpeedCamera.CameraType.fixedRadar.plainName, "Speed camera")
        XCTAssertEqual(SpeedCamera.CameraType.redLight.plainName, "Red-light camera")
        XCTAssertEqual(SpeedCamera.CameraType.averageSpeed.plainName, "Average speed zone")
    }

    func testSpokenWarningUsesThePlainName() {
        let camera = SpeedCamera(id: UUID(), coordinate: here, headingDegrees: 0, beamAngle: 360, rangeMeters: 100, type: .fixedRadar)
        let alert = SpeedCameraAlert(camera: camera, level: .approaching, distanceMeters: 300, isOverLimit: false)
        XCTAssertEqual(CameraAlertCenter.spokenWarning(for: alert), "Speed camera ahead")
    }

    func testDistanceCountsDownAndGoesInsideTheZone() {
        let camera = SpeedCamera(id: UUID(), coordinate: here, headingDegrees: 0, beamAngle: 360, rangeMeters: 100, type: .fixedRadar)
        let far = SpeedCameraAlert(camera: camera, level: .approaching, distanceMeters: 322, isOverLimit: false)
        XCTAssertEqual(far.formattedDistance(usesMiles: true), "0.2 mi")
        XCTAssertEqual(far.formattedDistance(usesMiles: false), "320 m")
        let near = SpeedCameraAlert(camera: camera, level: .approaching, distanceMeters: 100, isOverLimit: false)
        XCTAssertEqual(near.formattedDistance(usesMiles: true), "350 ft")
        XCTAssertNil(SpeedCameraAlert(camera: camera, level: .inZone, distanceMeters: 0, isOverLimit: false).formattedDistance(usesMiles: true))
    }

    func testMarkerReadsOutTheWarning() {
        let camera = SpeedCamera(id: UUID(), coordinate: here, headingDegrees: 0, beamAngle: 360, rangeMeters: 100,
                                 type: .fixedRadar, maxSpeedKph: 40)
        let alert = SpeedCameraAlert(camera: camera, level: .approaching, distanceMeters: 322, isOverLimit: false)
        XCTAssertEqual(CameraMarker(camera: camera, warning: alert).accessibilityText, "Speed camera in 0.2 miles, limit 25")
        let over = SpeedCameraAlert(camera: camera, level: .approaching, distanceMeters: 322, isOverLimit: true)
        XCTAssertEqual(CameraMarker(camera: camera, warning: over).accessibilityText,
                       "Speed camera in 0.2 miles, limit 25, you're over the limit")
        XCTAssertEqual(CameraMarker(camera: camera).accessibilityText, "Speed camera, 25 mph")
    }
}

final class StopSignParsingTests: XCTestCase {
    func testAllWayStopIsRecognised() throws {
        let json = """
        {"elements":[{"type":"node","id":1,"lat":40.7,"lon":-73.9,"tags":{"highway":"stop","stop":"all"}},
                     {"type":"node","id":2,"lat":40.7,"lon":-73.9,"tags":{"highway":"stop"}},
                     {"type":"node","id":3,"lat":40.7,"lon":-73.9,"tags":{"highway":"traffic_signals","stop":"all"}}]}
        """
        let signals = try XCTUnwrap(TrafficSignalService.parseOverpass(Data(json.utf8)))
        XCTAssertEqual(signals.map { $0.isAllWay == true }, [true, false, false])
        XCTAssertEqual(signals.map(\.kind), [.stop, .stop, .light])
    }
}
