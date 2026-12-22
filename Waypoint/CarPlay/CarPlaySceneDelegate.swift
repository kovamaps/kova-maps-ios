import CarPlay
import OSLog
import CoreLocation
import Observation
import UIKit

/// The entry point for the car screen. iOS creates this scene alongside (or instead of) the phone
/// window when the device connects to a CarPlay head unit, and tears it down on disconnect.
///
/// Named in `Info.plist` under `UIApplicationSceneManifest` as
/// `$(PRODUCT_MODULE_NAME).CarPlaySceneDelegate`, which is why the class is `@objc`-visible.
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private var controller: CarPlayController?
    private var mapViewController: CarPlayMapViewController?

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController,
        to window: CPWindow
    ) {
        // Read the last switches Tower sent before deciding. Opened straight from the car, the
        // phone's screen hadn't loaded them yet, so the switch below always read "on".
        _ = RemoteConfigService.shared
        // Used from the car alone, the phone's screen never comes forward to check in, so the car
        // screen refreshes too (the hourly check-in and a throttled fetch), as Android Auto does.
        Task { await RemoteConfigService.shared.refresh() }
        // Switched off from Kova Tower: a plain notice instead of the map, and none of the
        // car screen's location or routing work starts.
        guard RemoteFlags.allows(.carPlay) else {
            window.rootViewController = CarPlayUnavailableViewController()
            interfaceController.setRootTemplate(CPMapTemplate(), animated: false, completion: CarPlayTemplateResult.logged("set placeholder"))
            return
        }
        CarScreen.shared.isConnected = true
        let mapViewController = CarPlayMapViewController()
        mapViewController.contentStyle = templateApplicationScene.contentStyle
        window.rootViewController = mapViewController
        // Connected behind the Dashboard (a trip started on the phone with the car showing its
        // Dashboard): no background event will come, so the map starts off the window and
        // waits for the foreground. Two Kova maps drawing at once froze a car (build 48).
        mapViewController.loadViewIfNeeded()
        let onShow = templateApplicationScene.activationState == .foregroundActive
            || templateApplicationScene.activationState == .foregroundInactive
        mapViewController.setShowing(onShow)
        self.mapViewController = mapViewController
        controller = CarPlayController(
            interfaceController: interfaceController,
            mapViewController: mapViewController
        )
    }

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didDisconnectInterfaceController interfaceController: CPInterfaceController,
        from window: CPWindow
    ) {
        // Stop the glide first: its display link holds it, and it holds the map, so letting go
        // of the controller alone left both alive and drawing after every disconnect.
        controller?.tearDown()
        mapViewController?.tearDown()
        controller = nil
        mapViewController = nil
        CarScreen.shared.isConnected = false
    }

    /// `kovamaps://carplay`, opened from the Dashboard card's buttons to bring this screen up.
    /// The shortcut itself was posted already and is taken by the controller.
    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        // The map goes on show in `sceneWillEnterForeground`, not here: the link can arrive
        // with the Dashboard still in front, and two Kova maps must not draw at once.
        Logger(subsystem: "com.danielguzman.waypoint", category: "CarPlayDashboard").notice("Car scene got link: \(URLContexts.count, privacy: .public)")
        URLContexts.forEach { Self.handle($0.url) }
    }

    /// Opened with the car not yet showing Kova (a widget tap from CarPlay's widget screen).
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        connectionOptions.urlContexts.forEach { Self.handle($0.url) }
    }

    /// `kovamaps://carplay` only brings this screen up. No link starts a trip on the car: there
    /// is no confirming on a car screen, and any app can open a `kovamaps://` link. The widget's
    /// Drive Home is an App Intent (`DriveHomeIntent`).
    @MainActor
    static func handle(_ url: URL) {
        Logger(subsystem: "com.danielguzman.waypoint", category: "CarPlayDashboard")
            .notice("Car link ignored unless it only opens the screen: \(url.host() ?? "", privacy: .private)")
    }

    // On show and off: only one Kova map draws on the car at a time.
    func sceneWillEnterForeground(_ scene: UIScene) {
        mapViewController?.setShowing(true)
        Task { await RemoteConfigService.shared.refresh() }
    }
    func sceneDidEnterBackground(_ scene: UIScene) { mapViewController?.setShowing(false) }

    /// The car says whether its map should be light or dark (its own day and night setting,
    /// or the headlights). This is the car's word, not the phone's appearance: read from the
    /// view's traits, a phone in Dark Mode drew a night map on a car set to day.
    func contentStyleDidChange(_ contentStyle: UIUserInterfaceStyle) {
        mapViewController?.contentStyle = contentStyle
    }

    /// The car tells us which part of the screen its own panels aren't covering; the map insets
    /// itself by that so the route and the car's position stay clear of the guidance card.
    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didChangeSafeAreaInsets insets: UIEdgeInsets
    ) {
        controller?.updateSafeArea(insets)
    }
}

/// What the car screen shows while CarPlay is switched off from Kova Tower.
final class CarPlayUnavailableViewController: UIViewController {
    static let message = "Kova is unavailable in the car right now"

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let label = UILabel()
        label.text = Self.message
        label.textColor = .white
        label.font = .preferredFont(forTextStyle: .title2)
        label.textAlignment = .center
        label.numberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24),
        ])
    }
}

/// Whether a car screen is showing Kova. The phone's map reads it to draw at half its rate
/// while there are two maps to draw; see `MapboxFrameRate`.
@Observable
@MainActor
final class CarScreen {
    static let shared = CarScreen()
    static let didChange = Notification.Name("waypoint.carScreen.didChange")

    var isConnected = false {
        didSet { if isConnected != oldValue { NotificationCenter.default.post(name: Self.didChange, object: nil) } }
    }

    /// The posted limit on the road being driven, for the sign on the car's map. Set by the
    /// phone's screen, which is what looks limits up.
    var speedLimit: Int?
    /// Kova's card is on show on the car's Dashboard (the main car scene may not be connected).
    var isDashboardShowing = false {
        didSet { if isDashboardShowing != oldValue { NotificationCenter.default.post(name: Self.didChange, object: nil) } }
    }
    /// A Kova map is drawing on the car, full screen or on the Dashboard: the phone's map
    /// keeps to the car's lower frame rate then.
    var isDrawingOnCar: Bool { isConnected || isDashboardShowing }
    /// The trip's route, for the line on the Dashboard card. Empty with no trip.
    var routeCoordinates: [CLLocationCoordinate2D] = []
    var speedLimitUnit = "mph"

    /// Voice muted for this trip, from the speaker button on the car's map. The car and the
    /// phone each have a voice; both follow this.
    var isVoiceMuted = UserDefaults.standard.bool(forKey: Preferences.voiceMutedKey)

    #if DEBUG
    /// `-WaypointDebugCarConnected YES` pretends a car screen is connected, so what the phone
    /// does during a car trip can be checked on a simulator, which cannot run CarPlay.
    private init() { isConnected = UserDefaults.standard.bool(forKey: "WaypointDebugCarConnected") }
    #else
    private init() {}
    #endif
}
