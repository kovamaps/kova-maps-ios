import CoreLocation
import MapboxMaps
import SwiftUI
import XCTest
@testable import Waypoint

/// Renders every camera tile and both signal markers, so the design can be looked at without
/// driving to one. Writes a PNG only when KOVA_RENDER_DIR is set; otherwise just checks they draw.
@MainActor
final class CameraMarkerRenderTests: XCTestCase {
    func testMarkerReuse() {
        let cache = CameraMarkerCache()
        let camera = SpeedCamera(id: UUID(), coordinate: .init(latitude: 40, longitude: -74),
            headingDegrees: 0, beamAngle: 360, rangeMeters: 50, type: .trafficCamera, maxSpeedKph: nil)
        var builds = 0
        for miles in [true, true, false] {
            let key = CameraMarkerCache.Key(revision: 1, enforcement: false, tolls: false,
                                            traffic: true, miles: miles, ahead: nil)
            _ = cache.markers(key: key, cameras: [camera]) { item in
                builds += 1
                return MapViewAnnotation(coordinate: item.coordinate) { EmptyView() }
            }
        }
        XCTAssertEqual(builds, 2)
    }

    func testTollCountdownIsVisibleBelowTheSign() throws {
        let toll = SpeedCamera(id: UUID(), coordinate: .init(latitude: 40, longitude: -74),
                               headingDegrees: 0, beamAngle: 360, rangeMeters: 60, type: .tollGantry)
        let alert = SpeedCameraAlert(camera: toll, level: .approaching, distanceMeters: 120, isOverLimit: false)
        let warning = ShownCameraWarning(alert, usesMiles: true)
        // Keep the sign fixed and compare only the area below it as the distance changes.
        func countdown(_ distance: String) throws -> Data {
            let marker = CameraMarker(camera: toll, warning: warning, distanceText: distance)
                .frame(width: 160, height: 100, alignment: .top)
            let renderer = ImageRenderer(content: marker)
            renderer.scale = 1
            let image = try XCTUnwrap(renderer.cgImage)
            let strip = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: 42, width: 160, height: 58)))
            return try XCTUnwrap(UIImage(cgImage: strip).pngData())
        }
        XCTAssertNotEqual(try countdown("400 ft"), try countdown("50 ft"))
    }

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
                CameraMarker(camera: speed, warning: ShownCameraWarning(SpeedCameraAlert(camera: speed, level: .approaching, distanceMeters: 320, isOverLimit: false), usesMiles: true), distanceText: SpeedCameraAlert(camera: speed, level: .approaching, distanceMeters: 320, isOverLimit: false).formattedDistance(usesMiles: true))
                CameraMarker(camera: speed, warning: ShownCameraWarning(SpeedCameraAlert(camera: speed, level: .approaching, distanceMeters: 120, isOverLimit: true), usesMiles: true), distanceText: SpeedCameraAlert(camera: speed, level: .approaching, distanceMeters: 120, isOverLimit: true).formattedDistance(usesMiles: true))
                CameraMarker(camera: red, warning: ShownCameraWarning(SpeedCameraAlert(camera: red, level: .approaching, distanceMeters: 2_000, isOverLimit: false), usesMiles: true), distanceText: SpeedCameraAlert(camera: red, level: .approaching, distanceMeters: 2_000, isOverLimit: false).formattedDistance(usesMiles: true))
                CameraMarker(camera: speed, warning: ShownCameraWarning(SpeedCameraAlert(camera: speed, level: .inZone, distanceMeters: 0, isOverLimit: false), usesMiles: true), distanceText: SpeedCameraAlert(camera: speed, level: .inZone, distanceMeters: 0, isOverLimit: false).formattedDistance(usesMiles: true))
                CameraMarker(camera: toll, warning: ShownCameraWarning(SpeedCameraAlert(camera: toll, level: .approaching, distanceMeters: 600, isOverLimit: false), usesMiles: true), distanceText: SpeedCameraAlert(camera: toll, level: .approaching, distanceMeters: 600, isOverLimit: false).formattedDistance(usesMiles: true))
                SpeedLimitSign(speedLimit: 25, unitLabel: "mph", isCameraWarning: true).fixedSize()
            }
        }
        .padding(20)
        .padding(.bottom, 24)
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
        XCTAssertEqual(CameraAlertCenter.spokenWarning(for: camera.type), "Speed camera ahead")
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

    /// The map's copy of the warning changes when the warning does, not with the distance.
    func testShownWarningIgnoresTheCountdown() {
        let camera = SpeedCamera(id: UUID(), coordinate: here, headingDegrees: 0, beamAngle: 360, rangeMeters: 100,
                                 type: .fixedRadar, maxSpeedKph: 40)
        func shown(_ metres: Double) -> ShownCameraWarning {
            ShownCameraWarning(SpeedCameraAlert(camera: camera, level: .approaching, distanceMeters: metres, isOverLimit: false), usesMiles: true)
        }
        // The countdown is not part of it: the map is not rebuilt as the distance ticks.
        XCTAssertEqual(shown(100), shown(300))
        XCTAssertEqual(shown(100).limit, 25)
        let red = SpeedCamera(id: UUID(), coordinate: here, headingDegrees: 0, beamAngle: 360, rangeMeters: 60,
                              type: .redLight, maxSpeedKph: 40)
        XCTAssertNil(ShownCameraWarning(SpeedCameraAlert(camera: red, level: .approaching, distanceMeters: 50, isOverLimit: false),
                                        usesMiles: true).limit)
    }

    func testMarkerReadsOutTheWarning() {
        let camera = SpeedCamera(id: UUID(), coordinate: here, headingDegrees: 0, beamAngle: 360, rangeMeters: 100,
                                 type: .fixedRadar, maxSpeedKph: 40)
        let alert = SpeedCameraAlert(camera: camera, level: .approaching, distanceMeters: 322, isOverLimit: false)
        XCTAssertEqual(CameraMarker(camera: camera, warning: ShownCameraWarning(alert, usesMiles: true), distanceText: "0.2 mi").accessibilityText, "Speed camera in 0.2 miles, limit 25")
        let over = SpeedCameraAlert(camera: camera, level: .approaching, distanceMeters: 322, isOverLimit: true)
        XCTAssertEqual(CameraMarker(camera: camera, warning: ShownCameraWarning(over, usesMiles: true), distanceText: "0.2 mi").accessibilityText,
                       "Speed camera in 0.2 miles, limit 25, you're over the limit")
        XCTAssertEqual(CameraMarker(camera: camera).accessibilityText, "Speed camera, limit 25 mph")
    }
}

final class CameraDirectionTests: XCTestCase {
    /// 14th St NW: driving north past the northbound camera puts the car in the southbound
    /// camera's cone (it points north, at southbound traffic). With its northbound partner beside
    /// it, that one is not this car's camera; a southbound car is warned of it.
    func testCameraBehindWatchingTheOtherWayDoesNotWarn() {
        let pole = CLLocationCoordinate2D(latitude: 38.91488, longitude: -77.03205)
        let southbound = SpeedCamera(id: UUID(), coordinate: pole, headingDegrees: 0, beamAngle: 40,
                                     rangeMeters: 100, type: .fixedRadar, maxSpeedKph: 40)
        let inCone = RadarGeometry.destination(from: pole, bearingDegrees: 0, distanceMeters: 50)
        func fix(course: Double) -> CLLocation {
            CLLocation(coordinate: inCone, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                       course: course, speed: 12, timestamp: Date())
        }
        let northbound = SpeedCamera(id: UUID(), coordinate: RadarGeometry.destination(from: pole, bearingDegrees: 200, distanceMeters: 20),
                                     headingDegrees: 180, beamAngle: 40, rangeMeters: 100, type: .fixedRadar, maxSpeedKph: 40)
        // The pair: northbound, past the northbound camera (its cone behind), nothing warns.
        XCTAssertNil(SpeedCameraAlertEvaluator.evaluate(location: fix(course: 0), cameras: [southbound, northbound]))
        XCTAssertEqual(SpeedCameraAlertEvaluator.evaluate(location: fix(course: 180), cameras: [southbound, northbound])?.camera.id,
                       southbound.id)
        // Cameras on crossing approaches of one junction are not a pair: the one whose cone the
        // car is in keeps warning though the other, beside it, faces the car's way.
        let westbound = SpeedCamera(id: UUID(), coordinate: RadarGeometry.destination(from: pole, bearingDegrees: 90, distanceMeters: 20),
                                    headingDegrees: 90, beamAngle: 40, rangeMeters: 100, type: .fixedRadar, maxSpeedKph: 40)
        XCTAssertEqual(SpeedCameraAlertEvaluator.evaluate(location: fix(course: 0), cameras: [southbound, westbound])?.camera.id,
                       southbound.id)
        // A lone camera keeps warning either way: OSM maps `direction` both ways, and a
        // rear-facing camera watches traffic driving away from it.
        XCTAssertEqual(SpeedCameraAlertEvaluator.evaluate(location: fix(course: 0), cameras: [southbound])?.level, .inZone)
        // Direction unknown: a disc, which every way of driving can be in.
        let disc = SpeedCamera(id: UUID(), coordinate: pole, headingDegrees: 0, beamAngle: 360, rangeMeters: 100, type: .fixedRadar)
        XCTAssertEqual(SpeedCameraAlertEvaluator.evaluate(location: fix(course: 0), cameras: [disc])?.level, .inZone)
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
