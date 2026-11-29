import Foundation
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
    /// Camera and toll warnings have their own: posted under the turn's, one replaced the next
    /// instruction on the Lock Screen.
    private static let alertIdentifier = "com.danielguzman.waypoint.cameraAlert"
    /// One sequence per kind, so a warning never cancels a turn still waiting on the check.
    @ObservationIgnored private var postSequence = 0
    /// Bumped by each alert asked for while backgrounded; read by `CameraAlertCenter` to know
    /// which alert notification was its own.
    @ObservationIgnored private(set) var alertSequence = 0
    /// How long a permission lookup is waited on, here and on Settings → Notifications. A fresh
    /// iPhone Duo simulator never answered it at all.
    nonisolated static let permissionTimeout: Duration = .seconds(3)

    /// The notification permission, or nil when iOS hasn't answered within `timeout`. Returns
    /// on time even if the lookup never completes (an `await` on it alone would not).
    nonisolated static func authorizationStatus(within timeout: Duration = permissionTimeout) async -> UNAuthorizationStatus? {
        await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            UNUserNotificationCenter.current().getNotificationSettings { once.resume($0.authorizationStatus) }
            Task {
                try? await Task.sleep(for: timeout)
                once.resume(nil)
            }
        }
    }

    /// Asks once, when a trip first starts from the phone; iOS answers at once after that.
    func requestAuthorization() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    /// Only actually posts when backgrounded — the on-screen banner and spoken guidance already
    /// cover the foreground case, so duplicating it there would just be noise.
    func postNextTurn(_ text: String, isAlert: Bool = false) {
        guard Preferences.turnNotifications(), UIApplication.shared.applicationState != .active else { return }
        // Permission read live, not cached at the start of the trip: it may have been granted
        // since in Settings, or the trip started from CarPlay or a resumed trip, which never ask.
        if isAlert { alertSequence += 1 } else { postSequence += 1 }
        let sequence = isAlert ? alertSequence : postSequence
        Task {
            let status = await Self.authorizationStatus()
            // Two quick updates can come back from the check in either order; only the newest
            // posts, so an older instruction never replaces it.
            // Nor after the trip ended (`clear()` bumps the sequence) or the app came forward.
            guard sequence == (isAlert ? alertSequence : postSequence), Preferences.turnNotifications(),
                  UIApplication.shared.applicationState != .active else { return }
            switch status {
            // No answer within 3 s: posted anyway, and iOS drops it if notifications aren't
            // allowed, rather than the turn waiting on a lookup that may never return.
            case .authorized, .provisional, .ephemeral, nil:
                Self.post(text, identifier: isAlert ? Self.alertIdentifier : Self.identifier)
                // A camera or road alert is about what was ahead before this turn: it doesn't
                // stay on the Lock Screen under the next instruction.
                if !isAlert { Self.remove([Self.alertIdentifier]) }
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

    /// The camera warning that posted alert `sequence` is over: its notification goes, unless a
    /// newer alert (a closure ahead, the next camera) has replaced it since.
    func clearAlert(ifLatestIs sequence: Int) {
        guard sequence == alertSequence else { return }
        alertSequence += 1
        Self.remove([Self.alertIdentifier])
    }

    func clear() {
        postSequence += 1
        alertSequence += 1
        Self.remove([Self.identifier, Self.alertIdentifier])
    }

    private static func remove(_ ids: [String]) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
    }
}

/// Resumes a continuation with whichever answer comes first; later ones are dropped.
private final class ResumeOnce<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = continuation }

    func resume(_ value: Value) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}
