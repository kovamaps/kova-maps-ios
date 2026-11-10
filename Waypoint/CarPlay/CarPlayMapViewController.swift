import CarPlay
import MapboxMaps
import UIKit

/// Mapbox's driving styles: bright by day, dark by night so the dash isn't a glare after sunset.
enum CarPlayMapStyle {
    static func uri(for interface: UIUserInterfaceStyle) -> StyleURI {
        let raw = interface == .dark ? "mapbox://styles/mapbox/navigation-night-v1"
                                     : "mapbox://styles/mapbox/navigation-day-v1"
        return StyleURI(rawValue: raw) ?? .streets
    }
}

/// Mapbox renders beneath CarPlay's system templates; routes still come from the existing services.
final class CarPlayMapViewController: UIViewController {
    private let mapView = MapView(frame: .zero, mapInitOptions: MapInitOptions(styleURI: CarPlayMapStyle.uri(for: .light)))
    private var appliedInterfaceStyle = UIUserInterfaceStyle.light
    private var routeCoordinates: [CLLocationCoordinate2D] = []
    private var routeManager: PolylineAnnotationManager?
    private var safeInsets = UIEdgeInsets.zero

    override func viewDidLoad() {
        super.viewDidLoad()
        mapView.frame = view.bounds
        mapView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        mapView.location.options.puckType = .puck2D()
        mapView.ornaments.options.compass.visibility = .hidden
        mapView.ornaments.options.scaleBar.visibility = .hidden
        routeManager = mapView.annotations.makePolylineAnnotationManager()
        routeManager?.lineCap = .round
        routeManager?.lineJoin = .round
        view.addSubview(mapView)
        draw(route: routeCoordinates)
        // CarPlay flips the screen's appearance at dusk (or with the car's lights); follow it.
        applyInterfaceStyle()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.applyInterfaceStyle()
        }
    }

    private func applyInterfaceStyle() {
        let style: UIUserInterfaceStyle = traitCollection.userInterfaceStyle == .dark ? .dark : .light
        guard style != appliedInterfaceStyle else { return }
        appliedInterfaceStyle = style
        mapView.mapboxMap.loadStyle(CarPlayMapStyle.uri(for: style))
    }

    func applySafeArea(_ insets: UIEdgeInsets) {
        safeInsets = insets
        mapView.ornaments.options.logo.margins = CGPoint(x: insets.left + 8, y: insets.bottom + 8)
        mapView.ornaments.options.attributionButton.margins = CGPoint(x: insets.right + 8, y: insets.bottom + 8)
        mapView.mapboxMap.setCamera(to: CameraOptions(padding: insets))
    }

    func draw(route coordinates: [CLLocationCoordinate2D]) {
        routeCoordinates = coordinates
        guard coordinates.count > 1 else { routeManager?.annotations = []; return }
        routeManager?.annotations = [PolylineAnnotation(lineCoordinates: coordinates)
            .lineColor(.systemBlue).lineWidth(8)]
    }

    func clearRoute() { draw(route: []) }

    func showWholeRoute() {
        guard routeCoordinates.count > 1 else { return }
        let padding = UIEdgeInsets(top: safeInsets.top + 40, left: safeInsets.left + 40,
                                   bottom: safeInsets.bottom + 40, right: safeInsets.right + 40)
        guard let camera = try? mapView.mapboxMap.camera(
            for: routeCoordinates, camera: CameraOptions(bearing: 0, pitch: 0),
            coordinatesPadding: padding, maxZoom: 19, offset: nil) else { return }
        mapView.camera.ease(to: camera, duration: 0.5)
    }

    func follow(_ location: CLLocation, matchedCourse: CLLocationDirection?, heading: CLLocationDirection?) {
        let zoom = MapboxCameraBridge.zoom(distance: 500, latitude: location.coordinate.latitude,
                                           height: max(view.bounds.height, 1))
        let bearing = Self.followBearing(matchedCourse: matchedCourse, course: location.course,
                                         speed: location.speed, heading: heading)
        mapView.camera.ease(to: CameraOptions(center: location.coordinate, padding: safeInsets,
                                              zoom: zoom, bearing: bearing, pitch: 50),
                            duration: 0.4, curve: .linear)
    }

    /// Below this a GPS course is noise: stopped at a light it swings to any direction.
    static let minimumCourseSpeed: CLLocationSpeed = 1.5

    /// Which way is up on the car screen. The road the trip is on comes first, since it is right
    /// even when stopped or under a bridge; then the way the car is actually moving; and the
    /// phone's compass only when there's nothing better, because a phone in a cup holder points
    /// wherever it was dropped. Nil leaves the map's current orientation alone.
    static func followBearing(matchedCourse: CLLocationDirection?, course: CLLocationDirection,
                              speed: CLLocationSpeed, heading: CLLocationDirection?) -> CLLocationDirection? {
        func valid(_ value: CLLocationDirection?) -> CLLocationDirection? {
            guard let value, value.isFinite, (0..<360).contains(value) else { return nil }
            return value
        }
        if let matched = valid(matchedCourse) { return matched }
        if speed.isFinite, speed >= minimumCourseSpeed, let moving = valid(course) { return moving }
        return valid(heading)
    }

    func center(on location: CLLocation) {
        mapView.camera.ease(to: CameraOptions(center: location.coordinate, padding: safeInsets,
                                              zoom: 15, bearing: 0, pitch: 0), duration: 0.4)
    }

    func zoom(by factor: Double) {
        guard factor.isFinite, factor > 0 else { return }
        mapView.camera.ease(to: CameraOptions(zoom: min(22, max(0, mapView.mapboxMap.cameraState.zoom - log2(factor)))),
                            duration: 0.3)
    }
}
