import CarPlay
import MapboxMaps
import UIKit

/// The map CarPlay draws into. CarPlay hands the app a `CPWindow` on the car's screen and expects
/// a plain UIKit root view controller in it — the templates (buttons, trip previews, the guidance
/// panel) are drawn by the system on top, and this is only responsible for the map underneath.
///
/// Mapbox's UIKit `MapView` rather than its SwiftUI `Map`: the CarPlay window is UIKit, and the
/// parts that matter here (setting a camera every GPS fix, swapping the route line) are direct
/// calls on the map view instead of state changes waiting on a SwiftUI update. The route and
/// traffic are the same style content the phone's map draws.
final class CarPlayMapViewController: UIViewController {
    private lazy var mapView = MapView(
        frame: view.bounds,
        mapInitOptions: MapInitOptions(styleURI: .standard)
    )
    private var routeCoordinates: [CLLocationCoordinate2D] = []
    /// The area not covered by the system's own panels; used as camera padding.
    private var safeInsets: UIEdgeInsets = .zero

    override func viewDidLoad() {
        super.viewDidLoad()
        mapView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        mapView.location.options.puckType = .puck2D(.makeDefault(showBearing: true))
        mapView.location.options.puckBearingEnabled = true
        // The car's screen already has its own compass and scale furniture, and the templates
        // overlay the corners these would sit in.
        mapView.ornaments.options.compass.visibility = .hidden
        mapView.ornaments.options.scaleBar.visibility = .hidden
        view.addSubview(mapView)
        refreshStyleContent()
    }

    /// CarPlay reports the area not covered by the system's own panels. Padding the camera by it
    /// keeps the user's position and the route out from under the guidance card.
    func applySafeArea(_ insets: UIEdgeInsets) {
        safeInsets = insets
    }

    func draw(route coordinates: [CLLocationCoordinate2D]) {
        routeCoordinates = coordinates.count > 1 ? coordinates : []
        refreshStyleContent()
    }

    func clearRoute() {
        routeCoordinates = []
        refreshStyleContent()
    }

    private func refreshStyleContent() {
        let coordinates = routeCoordinates
        mapView.mapboxMap.setMapStyleContent {
            TrafficContent()
            StrokedLine(id: "carplay-route", coordinates: coordinates, strokes: [
                LineStroke(.blue.mix(with: .black, by: 0.45), width: 11),
                LineStroke(.blue, width: 8),
            ])
        }
    }

    /// Frames the whole trip, for the preview before the driver taps Go.
    func showWholeRoute() {
        guard routeCoordinates.count > 1 else { return }
        let padding = UIEdgeInsets(
            top: safeInsets.top + 40, left: safeInsets.left + 40,
            bottom: safeInsets.bottom + 40, right: safeInsets.right + 40
        )
        guard let camera = try? mapView.mapboxMap.camera(
            for: routeCoordinates,
            camera: CameraOptions(bearing: 0, pitch: 0),
            coordinatesPadding: padding,
            maxZoom: 17,
            offset: nil
        ) else { return }
        mapView.camera.ease(to: camera, duration: 0.6)
    }

    /// The driving camera: tight, tilted, turned to face the direction of travel.
    func follow(_ location: CLLocation, heading: CLLocationDirection?) {
        let camera = CameraOptions(
            center: location.coordinate,
            padding: safeInsets,
            zoom: MapboxCameraBridge.zoom(
                forDistance: 500,
                latitude: location.coordinate.latitude,
                viewportHeight: view.bounds.height
            ),
            bearing: heading ?? location.course,
            pitch: 50
        )
        mapView.camera.ease(to: camera, duration: 0.5)
    }

    /// Recenter without the driving tilt — what the map button does when not navigating.
    func center(on location: CLLocation) {
        let camera = CameraOptions(
            center: location.coordinate,
            padding: safeInsets,
            zoom: MapboxCameraBridge.zoom(
                forVisibleMetres: 1_200,
                latitude: location.coordinate.latitude,
                viewportHeight: view.bounds.height
            ),
            bearing: 0,
            pitch: 0
        )
        mapView.camera.ease(to: camera, duration: 0.5)
    }

    /// Scales the visible span by `factor` — 0.5 shows half as much ground, which is one zoom
    /// level in.
    func zoom(by factor: Double) {
        let current = mapView.mapboxMap.cameraState.zoom
        let target = min(max(current - log2(max(factor, 0.01)), 2), 20)
        mapView.camera.ease(to: CameraOptions(zoom: target), duration: 0.3)
    }
}
