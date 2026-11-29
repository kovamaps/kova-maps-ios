import CoreLocation
import Observation

/// The one camera warning for the trip, shared by the phone's screen and the car's.
///
/// Both screens feed it every fix. It speaks each camera once, through whichever screen owns
/// the trip's voice (`NavigationViewModel.onAlert`), so the phone and CarPlay running together
/// never say "Toll camera ahead" twice. Before this the warnings lived in the phone's map view:
/// a trip started from the car with the phone in a pocket had no camera warnings at all.
@Observable
@MainActor
final class CameraAlertCenter {
    static let shared = CameraAlertCenter()

    /// What to show right now, if anything.
    private(set) var current: SpeedCameraAlert?

    /// Called once when a camera first comes up, keyed by owner, so the car screen can show
    /// its own banner.
    @ObservationIgnored var onNewAlert: [UUID: (SpeedCameraAlert) -> Void] = [:]

    @ObservationIgnored private var announcedCameraID: UUID?
    @ObservationIgnored private var overLimitAnnounced: Set<UUID> = []
    @ObservationIgnored private var lastFix: Date?
    /// The background notification this camera's warning posted, if any, so it can be taken
    /// off the Lock Screen when the warning ends.
    @ObservationIgnored private var notificationSequence: Int?
    private let notifications: NavigationNotificationService

    private let cameras: SpeedCameraService
    private let navigation: NavigationViewModel

    init(cameras: SpeedCameraService = .shared, navigation: NavigationViewModel = .shared,
         notifications: NavigationNotificationService = .shared) {
        self.cameras = cameras
        self.navigation = navigation
        self.notifications = notifications
    }

    /// Speaks (and, backgrounded, posts) a warning, noting the notification it posted.
    private func announce(_ text: String) {
        if let posted = notifications.postingCameraAlert({ navigation.onAlert?(text) }) {
            notificationSequence = posted
        }
    }

    private func endNotification() {
        guard let notificationSequence else { return }
        notifications.clearCameraAlert(ifLatestIs: notificationSequence)
        self.notificationSequence = nil
    }

    /// Fetches the area's cameras and re-judges the warning for this fix. The same fix from
    /// both screens is judged once.
    func update(with location: CLLocation) {
        // Fetched while any camera group is on: traffic cameras alone still want their markers,
        // though the evaluator below only ever warns about the groups switched on.
        guard Preferences.anyCameraAlerts() else { clear(); return }
        cameras.refresh(around: location.coordinate)
        if lastFix == location.timestamp { return }
        lastFix = location.timestamp
        cameras.pruneExpiredReports()

        let alert = SpeedCameraAlertEvaluator.evaluate(location: location, cameras: cameras.cameras,
                                                       alerting: { Preferences.alerts(for: $0) })
        if alert != current { current = alert }
        guard let alert else {
            announcedCameraID = nil
            endNotification()
            return
        }
        if announcedCameraID != alert.camera.id {
            // The last camera's notification goes with it, even when the next one's warning
            // posts none (the phone in hand): it no longer describes what is ahead.
            endNotification()
            announcedCameraID = alert.camera.id
            announce(Self.spokenWarning(for: alert))
            Haptics.tap()
            for handler in onNewAlert.values { handler(alert) }
        } else if alert.level == .inZone, alert.isOverLimit, !overLimitAnnounced.contains(alert.camera.id) {
            overLimitAnnounced.insert(alert.camera.id)
            announce("You're over the limit")
        }
    }

    /// End of a trip, or the setting switched off.
    func clear() {
        endNotification()
        current = nil
        announcedCameraID = nil
        overLimitAnnounced = []
        lastFix = nil
    }

    nonisolated static func spokenWarning(for alert: SpeedCameraAlert) -> String {
        "\(alert.camera.type.title) ahead"
    }
}
