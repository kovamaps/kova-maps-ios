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
    /// Warnings have their own: posted under the turn's, one replaced the next instruction on
    /// the Lock Screen. Cameras apart from road alerts (tolls, closures), since a camera's lasts
    /// as long as its warning and a road alert's until the next turn.
    private static let cameraIdentifier = "com.danielguzman.waypoint.cameraAlert"
    private static let roadAlertIdentifier = "com.danielguzman.waypoint.roadAlert"
    /// The subway ride's timetable reminder, set ahead by `LiveActivityService`.
    nonisolated static let scheduledExitIdentifier = "navigation.scheduledExit"

    enum Kind {
        case turn, roadAlert, speedTrapReport, camera

        init(alert: NavigationAlert?) {
            switch alert {
            case nil: self = .turn
            case .road: self = .roadAlert
            case .speedTrapReport: self = .speedTrapReport
            case .camera: self = .camera
            }
        }
    }

    /// One sequence per kind, bumped by each post asked for while backgrounded and by each
    /// removal, so a post still waiting on the permission check never lands after a newer one
    /// of its kind or after its removal.
    @ObservationIgnored private var sequences: [Kind: Int] = [:]
    /// How long a permission lookup is waited on, here and on Settings → Notifications. A fresh
    /// iPhone Duo simulator never answered it at all.
    nonisolated static let permissionTimeout: Duration = .seconds(3)

    /// The notification permission, or nil when iOS hasn't answered within `timeout`. Returns
    /// on time even if the lookup never completes (an `await` on it alone would not).
    nonisolated static func authorizationStatus(within timeout: Duration = permissionTimeout) async -> UNAuthorizationStatus? {
        await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            let timer = Task {
                try? await Task.sleep(for: timeout)
                once.resume(nil)
            }
            // The timer goes as soon as iOS answers, rather than sleeping out its 3 s.
            UNUserNotificationCenter.current().getNotificationSettings {
                once.resume($0.authorizationStatus)
                timer.cancel()
            }
        }
    }

    /// Asks once, when a trip first starts from the phone; iOS answers at once after that.
    func requestAuthorization() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    func sequence(of kind: Kind) -> Int { sequences[kind, default: 0] }

    /// Runs `announce` (which speaks a camera warning through `NavigationViewModel.onAlert`) and
    /// returns the camera notification it asked for, if any, for `clearCameraAlert(ifLatestIs:)`.
    func postingCameraAlert(_ announce: () -> Void) -> Int? {
        let before = sequence(of: .camera)
        announce()
        let after = sequence(of: .camera)
        return after != before ? after : nil
    }

    /// Only actually posts when backgrounded — the on-screen banner and spoken guidance already
    /// cover the foreground case, so duplicating it there would just be noise.
    func postNextTurn(_ text: String, alert: NavigationAlert? = nil) {
        guard Preferences.turnNotifications(), UIApplication.shared.applicationState != .active else { return }
        let kind = Kind(alert: alert)
        if kind == .turn {
            // A toll or road alert is about what was ahead before this turn: it doesn't stay on
            // the Lock Screen under the next instruction. Removed now, as the turn is asked for,
            // so a turn whose permission check returns late can't take a newer alert with it.
            remove(.roadAlert)
            clearSpeedTrapReport()
        }
        // Permission read live, not cached at the start of the trip: it may have been granted
        // since in Settings, or the trip started from CarPlay or a resumed trip, which never ask.
        sequences[kind, default: 0] += 1
        let sequence = sequence(of: kind)
        Task {
            let status = await Self.authorizationStatus()
            // Two quick updates can come back from the check in either order; only the newest
            // posts, so an older instruction never replaces it.
            // Nor after the trip ended or the warning was over (both bump the sequence), or the
            // app came forward.
            guard sequence == self.sequence(of: kind), alert?.isAllowed != false, Preferences.turnNotifications(),
                  UIApplication.shared.applicationState != .active else { return }
            switch status {
            // No answer within 3 s: posted anyway, and iOS drops it if notifications aren't
            // allowed, rather than the turn waiting on a lookup that may never return.
            case .authorized, .provisional, .ephemeral, nil:
                Self.post(text, identifier: Self.identifier(for: kind))
            default: break
            }
        }
    }

    private static func identifier(for kind: Kind) -> String {
        switch kind {
        case .turn: identifier
        case .roadAlert: roadAlertIdentifier
        case .speedTrapReport: "com.danielguzman.waypoint.speedTrapReport"
        case .camera: cameraIdentifier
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

    /// The camera warning that posted camera notification `sequence` is over: its notification
    /// goes, unless the next camera's has replaced it since.
    func clearCameraAlert(ifLatestIs sequence: Int) {
        guard sequence == self.sequence(of: .camera) else { return }
        remove(.camera)
    }

    func clearSpeedTrapReport() {
        remove(.speedTrapReport)
    }

    func clear() {
        remove(.turn)
        remove(.roadAlert)
        clearSpeedTrapReport()
        remove(.camera)
    }

    /// At launch: whatever a killed or force-quit run left behind (a delivered turn, a reminder
    /// still pending for a ride long over) is not about any trip now.
    func clearLeftovers() {
        clear()
        let ids = [Self.scheduledExitIdentifier]
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
    }

    private func remove(_ kind: Kind) {
        sequences[kind, default: 0] += 1
        let ids = [Self.identifier(for: kind)]
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
    }
}

/// Shows the scheduled-exit reminder when it fires with the app in front (iOS otherwise drops it,
/// while the ride already counts as warned). Every other notification goes to the delegate that
/// was set before, if any, unchanged.
final class ForegroundNotificationPresenter: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = ForegroundNotificationPresenter()
    /// The delegate this one stands in front of. Held strongly: the center holds its delegate
    /// weakly, and it no longer holds that one.
    private var next: (any UNUserNotificationCenterDelegate)?

    @MainActor
    static func install() {
        let center = UNUserNotificationCenter.current()
        guard center.delegate !== shared else { return }
        shared.next = center.delegate
        center.delegate = shared
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        if notification.request.identifier == NavigationNotificationService.scheduledExitIdentifier {
            completionHandler([.banner, .sound])
        } else if let next, next.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:))) {
            next.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: completionHandler)
        } else {
            completionHandler([])
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let next, next.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:))) {
            next.userNotificationCenter?(center, didReceive: response, withCompletionHandler: completionHandler)
        } else {
            completionHandler()
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, openSettingsFor notification: UNNotification?) {
        next?.userNotificationCenter?(center, openSettingsFor: notification)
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
