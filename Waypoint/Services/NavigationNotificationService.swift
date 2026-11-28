import Observation
import UIKit
import UserNotifications

/// Posts a local notification with the next turn while the app is backgrounded during active
/// navigation. This is NOT push — there's no backend server to send anything from, so remote
/// notifications aren't something this app can honestly claim. It's a local reminder so
/// backgrounding the app mid-drive doesn't leave the driver with no idea what's coming up; the
/// same text the in-app voice guidance already speaks, just also shown on the lock screen.
@Observable
@MainActor
final class NavigationNotificationService {
    /// One for the app, so the phone's screen and CarPlay post (and clear) through the same one.
    static let shared = NavigationNotificationService()
    private static let identifier = "com.danielguzman.waypoint.nextTurn"
    func postNextTurn(_ text: String, isAlert: Bool = false) {
        guard Preferences.turnNotifications(), UIApplication.shared.applicationState != .active else { return }
        // Permission read live, not cached at the start of the trip: it may have been granted
        // since in Settings, or the trip started from CarPlay or a resumed trip, which never ask.
        if isAlert { alertSequence += 1 } else { postSequence += 1 }
        let sequence = isAlert ? alertSequence : postSequence
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            // Two quick updates can come back from the check in either order; only the newest
            // posts, so an older instruction never replaces it.
            // Nor after the trip ended (`clear()` bumps the sequence) or the app came forward.
            guard sequence == (isAlert ? alertSequence : postSequence), Preferences.turnNotifications(),
                  UIApplication.shared.applicationState != .active else { return }
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral: Self.post(text, identifier: isAlert ? Self.alertIdentifier : Self.identifier)
            default: break
            }
        }
    }

    private static func post(_ text: String, identifier: String) {
        let content = UNMutableNotificationContent()
        content.title = "Kova Maps"
        content.body = text
        // No sound: the in-app voice guidance already spoke this via AVSpeechSynthesizer:
        // a system notification sound on top would double up.
        content.sound = nil
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    func clear() {
        postSequence += 1
        alertSequence += 1
        let ids = [Self.identifier, Self.alertIdentifier]
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
    }
}
