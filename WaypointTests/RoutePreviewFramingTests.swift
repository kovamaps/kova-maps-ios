import MapKit
import XCTest
@testable import Waypoint

/// The route preview has to land in the map you can see, not under the directions card.
final class RoutePreviewFramingTests: XCTestCase {
    private let viewport = CGSize(width: 440, height: 956)
    private let route = MKMapRect(
        origin: MKMapPoint(CLLocationCoordinate2D(latitude: 40.690, longitude: -73.980)),
        size: MKMapSize(width: 20_000, height: 10_000)
    )

    func testWholeRouteSitsAboveTheCardAndClearOfTheControls() {
        let framed = MapViewModel.rect(framing: route, in: viewport, bottomInsetFraction: 0.46)
        let scale = framed.size.width / viewport.width

        XCTAssertEqual(framed.size.height / framed.size.width, viewport.height / viewport.width, accuracy: 0.0001,
                       "same shape as the window, so MapKit fits it exactly")
        let left = (route.minX - framed.minX) / scale
        let right = (route.maxX - framed.minX) / scale
        let top = (route.minY - framed.minY) / scale
        let bottom = (route.maxY - framed.minY) / scale
        XCTAssertGreaterThanOrEqual(left, 35.9)
        XCTAssertLessThanOrEqual(right, viewport.width - 75.9, "clear of the controls column")
        XCTAssertGreaterThanOrEqual(top, 117.9, "clear of the status bar and weather chip")
        XCTAssertLessThanOrEqual(bottom, viewport.height * 0.54 - 27.9, "above the card")
    }

    func testFullScreenMapStillLeavesAMargin() {
        let framed = MapViewModel.rect(framing: route, in: viewport, bottomInsetFraction: 0)
        XCTAssertTrue(framed.contains(route))
        XCTAssertGreaterThan(framed.size.width, route.size.width)
    }

    func testUnknownViewportFallsBackToTheBareRoute() {
        XCTAssertTrue(MKMapRectEqualToRect(MapViewModel.rect(framing: route, in: .zero, bottomInsetFraction: 0.46), route))
    }
}
