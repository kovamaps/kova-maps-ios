import SwiftUI
import UserNotifications

/// Whether iOS lets Kova Maps notify, and the one notification it posts: the next turn while
/// the app is in the background on a trip. There is no push, so nothing else to switch.
struct NotificationSettingsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(Preferences.turnNotificationsKey) private var turnNotifications = true
    @State private var status: UNAuthorizationStatus?

    var body: some View {
        Form {
            Section {
                LabeledContent("Notifications", value: Self.title(for: status))
                    .accessibilityIdentifier("notificationStatusRow")
                switch status {
                case .notDetermined:
                    Button("Allow Notifications") {
                        Task {
                            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                            await refresh()
                        }
                    }
                case .denied:
                    Button("Open iOS Settings") { SystemSettings.open() }
                default:
                    EmptyView()
                }
            } header: {
                Text("iOS Permission")
            } footer: {
                Text(status == .denied
                     ? "Notifications are off for Kova Maps in iOS Settings, so the switch below can't take effect until they're allowed there."
                     : "Kova Maps only notifies on a trip. Nothing is sent from a server.")
            }

            Section {
                Toggle("Turns and Alerts in Background", isOn: $turnNotifications)
                    .disabled(status == .denied)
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

    private func refresh() async {
        status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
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
