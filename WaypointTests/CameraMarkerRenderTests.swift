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
        let row = HStack(spacing: 18) {
            ForEach(SpeedCamera.CameraType.allCases) { type in
                CameraMarker(camera: SpeedCamera(id: UUID(), coordinate: here, headingDegrees: 0, beamAngle: 360,
                                                 rangeMeters: 50, type: type,
                                                 maxSpeedKph: type == .fixedRadar || type == .averageSpeed ? 40 : nil))
            }
            TrafficSignalMarker(kind: .stop)
            TrafficSignalMarker(kind: .light)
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
