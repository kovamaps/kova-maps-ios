import CarPlay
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
        // Switched off from Kova Tower: a plain notice instead of the map, and none of the
        // car screen's location or routing work starts.
        guard RemoteFlags.allows(.carPlay) else {
            window.rootViewController = CarPlayUnavailableViewController()
            interfaceController.setRootTemplate(CPMapTemplate(), animated: false, completion: CarPlayTemplateResult.logged("set placeholder"))
            return
        }
        let mapViewController = CarPlayMapViewController()
        window.rootViewController = mapViewController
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
        controller = nil
        mapViewController = nil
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
