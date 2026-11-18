import CarPlay
import Observation
import OSLog
import MapboxMaps
import UIKit

/// Kova's card on the CarPlay Dashboard, the home screen that shows a map beside Now Playing,
/// as Apple Maps has one. The car decides the card's size, not the app; Kova fills whatever it
/// is given. During a trip the car draws the next turn over the card itself, from the
/// navigation session, so the card only has to show the map.
///
/// Kept light on purpose: build 48 froze a real car with two full maps drawing at once. This
/// one is flat, has no 3D or hand-added layers, draws at 30 frames a second at most, and is
/// taken off the screen whenever the dashboard is not showing.
final class CarPlayDashboardSceneDelegate: UIResponder, CPTemplateApplicationDashboardSceneDelegate {
    private var mapViewController: CarPlayDashboardMapViewController?
    private let favorites = FavoritesStore()

    private weak var dashboard: CPDashboardController?

    /// Home set or cleared on the phone while the car is connected.
    private func observeFavorites() {
        withObservationTracking { _ = favorites.favorites } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, let dashboard = self.dashboard, self.mapViewController != nil else { return }
                dashboard.shortcutButtons = Self.shortcutButtons(self.favorites)
                self.observeFavorites()
            }
        }
    }

    // The Objective-C names pinned: these methods are optional, so a Swift name that did not
    // map to them would simply never be called, with no error anywhere.
    @objc(templateApplicationDashboardScene:didConnectDashboardController:toWindow:)
    func templateApplicationDashboardScene(_ scene: CPTemplateApplicationDashboardScene,
                                           didConnect dashboardController: CPDashboardController,
                                           to window: UIWindow) {
        Logger(subsystem: "com.danielguzman.waypoint", category: "CarPlayDashboard").notice("Dashboard card connected")
        _ = RemoteConfigService.shared
        guard RemoteFlags.allows(.carPlay) else { return }
        let controller = CarPlayDashboardMapViewController()
        window.rootViewController = controller
        mapViewController = controller
        dashboardController.shortcutButtons = Self.shortcutButtons(favorites)
        dashboard = dashboardController
        observeFavorites()
    }

    @objc(templateApplicationDashboardScene:didDisconnectDashboardController:fromWindow:)
    func templateApplicationDashboardScene(_ scene: CPTemplateApplicationDashboardScene,
                                           didDisconnect dashboardController: CPDashboardController,
                                           from window: UIWindow) {
        mapViewController?.tearDown()
        mapViewController = nil
    }

    func sceneDidBecomeActive(_ scene: UIScene) { mapViewController?.setShowing(true) }
    func sceneWillResignActive(_ scene: UIScene) { mapViewController?.setShowing(false) }

    /// Shown on the card when no trip is running. A tap opens Kova on the car with the trip
    /// to that place ready to go.
    @MainActor
    static func shortcutButtons(_ favorites: FavoritesStore) -> [CPDashboardButton] {
        var buttons: [CPDashboardButton] = []
        if let home = favorites.favorite(with: .home) {
            buttons.append(CPDashboardButton(titleVariants: ["Home"], subtitleVariants: ["Directions"],
                                             image: UIImage(systemName: "house.fill") ?? UIImage()) { _ in
                MainActor.assumeIsolated {
                    CarDashboardShortcut.post(.place(home.coordinate, name: "Home"))
                }
            })
        }
        buttons.append(CPDashboardButton(titleVariants: ["Favorites"], subtitleVariants: ["Saved places"],
                                         image: UIImage(systemName: "star.fill") ?? UIImage()) { _ in
            MainActor.assumeIsolated { CarDashboardShortcut.post(.favorites) }
        })
        return buttons
    }
}

/// A shortcut tapped on the dashboard card, for the car's main screen to act on once it opens.
/// Held until it is taken: the main screen may connect after the tap.
@MainActor
enum CarDashboardShortcut {
    enum Action { case place(CLLocationCoordinate2D, name: String), favorites }
    static let notification = Notification.Name("waypoint.carDashboard.shortcut")
    private(set) static var pending: Action?

    static func post(_ action: Action) {
        pending = action
        NotificationCenter.default.post(name: notification, object: nil)
    }

    static func take() -> Action? {
        defer { pending = nil }
        return pending
    }
}

/// The dashboard card's map: Mapbox's own dot, following, north up, flat.
final class CarPlayDashboardMapViewController: UIViewController {
    private let mapView = MapView(frame: .zero, mapInitOptions: MapInitOptions())

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        mapView.frame = view.bounds
        mapView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        applyStyle()
        mapView.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        mapView.location.options.puckType = .puck2D(.makeDefault(showBearing: true))
        mapView.location.options.puckBearing = .course
        mapView.location.options.puckBearingEnabled = true
        mapView.ornaments.logoView.transform = CGAffineTransform(scaleX: 0.5, y: 0.5)
        mapView.ornaments.attributionButton.transform = CGAffineTransform(scaleX: 0.55, y: 0.55)
        mapView.ornaments.logoView.alpha = 0.7
        mapView.ornaments.attributionButton.alpha = 0.7
        mapView.ornaments.options.compass.visibility = .hidden
        mapView.ornaments.options.scaleBar.visibility = .hidden
        mapView.gestures.options.panEnabled = false
        mapView.gestures.options.pinchEnabled = false
        view.addSubview(mapView)
        mapView.viewport.transition(to: mapView.viewport.makeFollowPuckViewportState(
            options: FollowPuckViewportStateOptions(zoom: 15, bearing: .constant(0), pitch: 0)))
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if previous?.userInterfaceStyle != traitCollection.userInterfaceStyle { applyStyle() }
    }

    /// Flat and plain, light by day and dark by night, matching the car's main map.
    private func applyStyle() {
        let night = traitCollection.userInterfaceStyle == .dark
        mapView.mapboxMap.mapStyle = .standard(theme: .default, lightPreset: night ? .night : .day,
                                               showPointOfInterestLabels: false, showTransitLabels: false,
                                               show3dObjects: false, roadsBrightness: 0.6)
    }

    /// Off the screen, the map is out of the window and Mapbox stops drawing it.
    func setShowing(_ showing: Bool) {
        if showing {
            if mapView.superview == nil { view.addSubview(mapView) }
        } else {
            mapView.removeFromSuperview()
        }
    }

    func tearDown() {
        mapView.viewport.idle()
        mapView.removeFromSuperview()
    }
}
