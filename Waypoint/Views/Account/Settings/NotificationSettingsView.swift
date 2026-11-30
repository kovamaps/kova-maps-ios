import SwiftUI
import UserNotifications

/// Whether iOS lets Kova Maps notify, and the one notification it posts: the next turn while
/// the app is in the background on a trip. There is no push, so nothing else to switch.
struct NotificationSettingsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(Preferences.turnNotificationsKey) private var turnNotifications = true
    @State private var status: UNAuthorizationStatus?
    /// iOS hadn't answered after a few seconds. It normally answers at once; shown rather than
    /// "…" for good, and cleared if the answer does come.
    @State private var isUnavailable = false
    /// Bumped by each lookup, so only the newest one sets the row.
    @State private var lookup = 0

    var body: some View {
        Form {
            Section {
                LabeledContent("Notifications", value: statusTitle)
                    // VoiceOver would read the "…" placeholder out as punctuation.
                    .accessibilityValue(statusTitle == "…" ? "Checking" : statusTitle)
                    .accessibilityIdentifier("notificationStatusRow")
                switch status {
                case nil where isUnavailable:
                    Button("Open iOS Settings") { SystemSettings.open() }
                        .tint(.settingsAction)
                case .notDetermined:
                    Button("Allow Notifications") {
                        Task {
                            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                            await refresh()
                        }
                    }
                    .tint(.settingsAction)
                case .denied:
                    Button("Open iOS Settings") { SystemSettings.open() }
                        .tint(.settingsAction)
                default:
                    EmptyView()
                }
            } header: {
                Text("iOS Permission")
            } footer: {
                Text(permissionFooter)
            }

            Section {
                Toggle("Turns and Alerts in Background", isOn: $turnNotifications)
                    .disabled(status == .denied)
                    // Off mid-trip: what is already on the Lock Screen goes too. Switched on
                    // before iOS was ever asked: ask now. A trip started from CarPlay never
                    // asks, so a car-only driver would otherwise never be.
                    .onChange(of: turnNotifications) { _, on in
                        if !on { NavigationNotificationService.shared.clear(); return }
                        // Also when the lookup went unanswered: iOS only shows the prompt if it
                        // was never asked, and answers at once otherwise.
                        guard status == .notDetermined || status == nil else { return }
                        Task {
                            await NavigationNotificationService.shared.requestAuthorization()
                            await refresh()
                        }
                    }
            } footer: {
                Text("While you navigate with another app open or the phone locked, the next instruction appears as a notification, and so do camera, toll and road alerts. The Live Activity on the Lock Screen shows the trip either way.")
            }
        }
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .task { await refresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await refresh() } }
        }
    }

    private var statusTitle: String {
        status == nil && isUnavailable ? "Unavailable" : Self.title(for: status)
    }

    private var permissionFooter: String {
        switch status {
        case .denied:
            "Notifications are off for Kova Maps in iOS Settings, so the switch below can't take effect until they're allowed there."
        case .notDetermined:
            "Allow notifications above for Turns and Alerts in Background to work. Kova Maps only notifies on a trip; nothing is sent from a server."
        case nil where isUnavailable:
            "iOS hasn't said whether Kova Maps may notify. You can check in iOS Settings."
        default:
            "Kova Maps only notifies on a trip. Nothing is sent from a server."
        }
    }

    private func refresh() async {
        lookup += 1
        let asked = lookup
        // One lookup per refresh. After 3 seconds without an answer the row says
        // "Unavailable" (on the first lookup or a later one, back from iOS Settings); the same
        // lookup's answer still replaces that if it comes within 30 seconds. The wait is
        // bounded, so a lookup iOS never answers doesn't leave this page's task suspended.
        let unavailableAfter = Task {
            try? await Task.sleep(for: NavigationNotificationService.permissionTimeout)
            guard !Task.isCancelled, lookup == asked else { return }
            status = nil
            isUnavailable = true
        }
        let answer = await NavigationNotificationService.authorizationStatus(
            within: NavigationNotificationService.permissionTimeout + .seconds(30))
        unavailableAfter.cancel()
        guard let answer, lookup == asked else { return }
        status = answer
        isUnavailable = false
    }

    static func title(for status: UNAuthorizationStatus?) -> String {
        switch status {
        case .authorized, .provisional, .ephemeral: "Allowed"
        case .denied: "Off"
        case .notDetermined: "Not Asked Yet"
        case nil: "…"
        @unknown default: "Unknown"
        }
    }
}

/// The app's own page in the Settings app, where location, notifications and the rest are set.
enum SystemSettings {
    @MainActor static func open() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}
