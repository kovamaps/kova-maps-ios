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
    /// Asks once, when a trip first starts from the phone; iOS answers at once after that.
    func requestAuthorization() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    /// Only actually posts when backgrounded — the on-screen banner and spoken guidance already
    /// cover the foreground case, so duplicating it there would just be noise.
    ///
    /// Posted at once, with no permission look-up first: iOS drops a request the app isn't
    /// allowed to show, and permission granted since in Settings, or never asked for on a trip
    /// started from CarPlay, is iOS's to judge. A look-up per turn also meant every turn waited
    /// on the notification service, and a slow answer held back or reordered the turns.
    func postNextTurn(_ text: String) {
        guard Preferences.turnNotifications(), UIApplication.shared.applicationState != .active else { return }
        Self.post(text)
    }

    private static func post(_ text: String) {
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
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.identifier])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.identifier])
    }
}
