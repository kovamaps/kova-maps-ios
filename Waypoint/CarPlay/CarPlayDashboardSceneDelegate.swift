import CarPlay
import Observation
import OSLog
import MapboxMaps
import SwiftUI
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
    private weak var scene: CPTemplateApplicationDashboardScene?

    private weak var dashboard: CPDashboardController?

    /// Home set or cleared on the phone while the car is connected.
    private func observeFavorites() {
        withObservationTracking { _ = favorites.favorites } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, let dashboard = self.dashboard, self.mapViewController != nil else { return }
                dashboard.shortcutButtons = Self.shortcutButtons(self.favorites, scene: self.scene)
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
        // Connected in the background (Kova's full map in front): the card's map waits off the
        // window until the Dashboard is really on show, so two car maps never draw at once.
        let onShow = scene.activationState == .foregroundActive || scene.activationState == .foregroundInactive
        controller.loadViewIfNeeded()
        controller.setShowing(onShow)
        CarScreen.shared.isDashboardShowing = onShow
        self.scene = scene
        dashboardController.shortcutButtons = Self.shortcutButtons(favorites, scene: scene)
        dashboard = dashboardController
        observeFavorites()
    }

    @objc(templateApplicationDashboardScene:didDisconnectDashboardController:fromWindow:)
    func templateApplicationDashboardScene(_ scene: CPTemplateApplicationDashboardScene,
                                           didDisconnect dashboardController: CPDashboardController,
                                           from window: UIWindow) {
        mapViewController?.tearDown()
        mapViewController = nil
        CarScreen.shared.isDashboardShowing = false
    }

    // Foreground and background, not active and inactive: Siri, a call or a notification over
    // the Dashboard makes it inactive but it is still on show.
    func sceneWillEnterForeground(_ scene: UIScene) {
        mapViewController?.setShowing(true)
        CarScreen.shared.isDashboardShowing = mapViewController != nil
    }
    func sceneDidEnterBackground(_ scene: UIScene) {
        mapViewController?.setShowing(false)
        CarScreen.shared.isDashboardShowing = false
    }

    /// Shown on the card when no trip is running. A tap opens Kova on the car with the trip
    /// to that place ready to go.
    @MainActor
    static func shortcutButtons(_ favorites: FavoritesStore, scene: CPTemplateApplicationDashboardScene?) -> [CPDashboardButton] {
        var buttons: [CPDashboardButton] = []
        // The tap is posted for the car's main screen, then that screen is brought forward:
        // a shortcut on its own changes nothing on the car (seen on build 56, 2026-11-18).
        // Opening Kova's own link from the Dashboard scene is how Apple's CarPlay navigation
        // sample brings its main scene up.
        // Weakly: the scene holds the buttons, which hold this.
        weak let scene = scene
        @MainActor func openKova() {
            guard let url = URL(string: "kovamaps://carplay") else { return }
            Logger(subsystem: "com.danielguzman.waypoint", category: "CarPlayDashboard")
                .notice("Dashboard opening Kova, scene present: \(scene != nil, privacy: .public)")
            scene?.open(url, options: nil) { opened in
                Logger(subsystem: "com.danielguzman.waypoint", category: "CarPlayDashboard")
                    .notice("Dashboard open result: \(opened, privacy: .public)")
                if !opened {
                    Logger(subsystem: "com.danielguzman.waypoint", category: "CarPlayDashboard")
                        .error("Dashboard shortcut could not bring Kova forward")
                }
            }
        }
        // A button made for one account does nothing once another is open (the buttons are
        // rebuilt right after, from the new account's places).
        let session = AccountSession.generation
        if let home = favorites.favorite(with: .home) {
            buttons.append(CPDashboardButton(titleVariants: ["Home"], subtitleVariants: ["Directions"],
                                             image: UIImage(systemName: "house.fill") ?? UIImage()) { _ in
                Logger(subsystem: "com.danielguzman.waypoint", category: "CarPlayDashboard").notice("Dashboard Home tapped")
                MainActor.assumeIsolated {
                    guard AccountSession.generation == session else { return }
                    CarDashboardShortcut.post(.place(home.coordinate, name: "Home"))
                    openKova()
                }
            })
        }
        buttons.append(CPDashboardButton(titleVariants: ["Favorites"], subtitleVariants: ["Saved places"],
                                         image: UIImage(systemName: "star.fill") ?? UIImage()) { _ in
            Logger(subsystem: "com.danielguzman.waypoint", category: "CarPlayDashboard").notice("Dashboard Favorites tapped")
            MainActor.assumeIsolated {
                CarDashboardShortcut.post(.favorites)
                openKova()
            }
        })
        return buttons
    }
}

/// A shortcut tapped on the dashboard card, for the car's main screen to act on once it opens.
/// Held until it is taken: the main screen may connect after the tap. Bound to the account
/// session it was tapped in: one taken after a sign-in or sign-out is dropped.
@MainActor
enum CarDashboardShortcut {
    enum Action { case place(CLLocationCoordinate2D, name: String), favorites }
    static let notification = Notification.Name("waypoint.carDashboard.shortcut")
    private(set) static var pending: Action?
    private static var postedAt = Date.distantPast
    private static var postedIn = 0

    static func post(_ action: Action, now: Date = Date()) {
        pending = action
        postedAt = now
        postedIn = AccountSession.generation
        NotificationCenter.default.post(name: notification, object: nil)
    }

    /// The tap still waiting, if it was made in the last 30 seconds and the same account is
    /// open; anything else is dropped.
    static func take(now: Date = Date()) -> Action? {
        defer { pending = nil }
        guard postedIn == AccountSession.generation else { return nil }
        return now.timeIntervalSince(postedAt) < 30 ? pending : nil
    }

    /// Drops a waiting tap (the account changed).
    static func cancel() {
        pending = nil
    }
}

/// The dashboard card's map: Mapbox's own dot, following, north up, flat.
final class CarPlayDashboardMapViewController: UIViewController {
    private let mapView = MapView(frame: .zero, mapInitOptions: MapInitOptions())
    private var routeManager: PolylineAnnotationManager?
    private var tracking = true
    private var thermalObserver: NSObjectProtocol?

    /// The card's rate: the car map's (`MapboxFrameRate.preferred`, following, on a car screen),
    /// so a hot phone draws the card at 20 fps along with the main car map instead of holding it
    /// at a fixed 30 while everything else backs off.
    static func frameRateRange(lowPowerMode: Bool, thermalState: ProcessInfo.ThermalState) -> CAFrameRateRange {
        let rate = MapboxFrameRate.preferred(lowPowerMode: lowPowerMode, thermalState: thermalState,
                                             following: true, carScreen: true)
        return CAFrameRateRange(minimum: min(15, rate), maximum: rate, preferred: rate)
    }

    private func applyFrameRate() {
        mapView.preferredFrameRateRange = Self.frameRateRange(
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalState: ProcessInfo.processInfo.thermalState)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        mapView.frame = view.bounds
        mapView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        applyStyle()
        applyFrameRate()
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyFrameRate() }
        }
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
        // The trip's route, so the card shows which road to follow and not only the dot.
        routeManager = mapView.annotations.makePolylineAnnotationManager()
        routeManager?.lineCap = .round
        routeManager?.lineJoin = .round
        routeManager?.lineEmissiveStrength = 1
        watchRoute()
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
            mapView.frame = view.bounds
            if mapView.superview == nil { view.addSubview(mapView) }
        } else {
            mapView.removeFromSuperview()
        }
    }

    private func watchRoute() {
        drawRoute(CarScreen.shared.routeCoordinates)
        withObservationTracking { _ = CarScreen.shared.routeCoordinates } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.tracking else { return }
                self.watchRoute()
            }
        }
    }

    private func drawRoute(_ coordinates: [CLLocationCoordinate2D]) {
        guard coordinates.count > 1 else { routeManager?.annotations = []; return }
        var casing = PolylineAnnotation(lineCoordinates: coordinates)
        casing.lineColor = StyleColor(UIColor(RouteLineStyle.blueEdge))
        casing.lineWidth = 9
        var line = PolylineAnnotation(lineCoordinates: coordinates)
        line.lineColor = StyleColor(UIColor(RouteLineStyle.blue))
        line.lineWidth = 6
        routeManager?.annotations = [casing, line]
    }

    func tearDown() {
        tracking = false
        if let thermalObserver { NotificationCenter.default.removeObserver(thermalObserver) }
        thermalObserver = nil
        mapView.viewport.idle()
        mapView.removeFromSuperview()
    }
}
