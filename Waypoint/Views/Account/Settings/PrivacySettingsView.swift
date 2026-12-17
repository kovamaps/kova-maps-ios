import CoreLocation
import SwiftUI

/// What Kova Maps knows and keeps: location access, history, storage on the phone, and the
/// little it shares.
struct PrivacySettingsView: View {
    var recents: RecentSearchesStore? = nil

    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(Preferences.sharesUsageCountKey) private var sharesUsageCount = true
    @AppStorage(Preferences.mapboxTelemetryKey) private var mapboxTelemetry = true
    /// Read in `.task`, not here: SwiftUI evaluates a `@State` default each time the Profile list
    /// rebuilds the row that opens this page, and `LocationAccess.current()` makes a location manager.
    @State private var location: LocationAccess?
    @State private var cacheBytes: Int64?
    @State private var clearing = CacheClearing.shared
    @State private var isConfirmingClearRecents = false
    @State private var isConfirmingClearCache = false

    @State private var confirmingTrips = false
    private let history = TripHistory.shared

    var body: some View {
        Form {
            Section {
                // The accessibility values stand in for "…", which VoiceOver reads as punctuation.
                LabeledContent("Location Access", value: location?.accessTitle ?? "…")
                    .accessibilityValue(location?.accessTitle ?? "Checking")
                    .accessibilityIdentifier("locationAccessRow")
                LabeledContent("Precise Location", value: location.map { $0.precise ? "On" : "Off" } ?? "…")
                    .accessibilityValue(location.map { $0.precise ? "On" : "Off" } ?? "Checking")
                Button("Change in iOS Settings") { SystemSettings.open() }
                    .tint(.settingsAction)
            } header: {
                Text("Location")
            } footer: {
                Text(location?.footer ?? "")
            }

            Section {
                Toggle("Remember Completed Trips", isOn: Binding(
                    get: { history.enabled }, set: { history.setEnabled($0) }
                ))
                Button("Clear Recent Trips", role: .destructive) { confirmingTrips = true }
                    .disabled(history.trips.isEmpty)
                    .confirmationDialog("Clear recent trips?", isPresented: $confirmingTrips, titleVisibility: .visible) {
                        Button("Clear Recent Trips", role: .destructive) { history.clear() }
                    }
            } footer: {
                Text("Keep up to 10 destinations, stops and travel modes on this device. Turning this off clears them. Your starting point and path are never saved.")
            }

            if let recents {
                Section {
                    Button("Clear Recent Searches", role: .destructive) { isConfirmingClearRecents = true }
                        .disabled(recents.recents.isEmpty)
                        .confirmationDialog("Clear recent searches?", isPresented: $isConfirmingClearRecents, titleVisibility: .visible) {
                            Button("Clear \(recents.recents.count) Recent\(recents.recents.count == 1 ? "" : "s")", role: .destructive) {
                                recents.clear()
                            }
                        }
                } header: {
                    Text("History")
                } footer: {
                    Text("The places and searches listed under Recents in search and on the You tab.")
                }
            }

            Section {
                LabeledContent("Place Data & Photos", value: clearing.isRunning
                               ? "Clearing…"
                               : cacheBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "…")
                .accessibilityValue(clearing.isRunning
                                    ? "Clearing"
                                    : cacheBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "Measuring")
                Button(role: .destructive) { isConfirmingClearCache = true } label: {
                    HStack {
                        Text("Clear Cache")
                        if clearing.isRunning { Spacer(); ProgressView().accessibilityLabel("Clearing") }
                    }
                }
                // Not mid-trip: the live map would have to fetch every tile around the car again.
                .disabled(clearing.isRunning || NavigationViewModel.shared.isActive)
                .confirmationDialog("Clear cached data?", isPresented: $isConfirmingClearCache, titleVisibility: .visible) {
                    Button("Clear Cache", role: .destructive) { clearCache() }
                } message: {
                    Text("Place details, photos and map tiles you've already looked at will load again from the network. Offline maps, favorites and recents stay.")
                }
                if let problem = clearing.problem {
                    // Orange on the icon only: orange text on a dark row is about 2.2:1.
                    Label {
                        Text(problem).foregroundStyle(.secondary)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    .font(.footnote)
                }
            } header: {
                Text("Storage")
            } footer: {
                Text(storageFooter)
            }

            Section {
                Toggle("Share Install Count", isOn: $sharesUsageCount)
                Toggle("Help Improve Mapbox Maps", isOn: $mapboxTelemetry)
            } header: {
                Text("Sharing")
            } footer: {
                Text("Share Install Count sends a random ID with the app and iOS version and your phone's UTC offset (not your time zone or location) when the app opens or comes back on screen, at most once an hour, and your account ID if you're signed in, so Kova can count installs and the hours they're used. Turning it off also stops the app from sending that ID with searches and directions. Help Improve Mapbox Maps lets Mapbox, which draws the map, collect anonymous usage data. Crash reports never leave the phone.")
            }

            Section {
                Link(destination: ProfileSheet.privacyPolicyURL) {
                    Label("Privacy Policy", systemImage: "hand.raised")
                }
                .tint(.settingsAction)
            }
        }
        .navigationTitle("Privacy & Data")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            location = LocationAccess.current()
            cacheBytes = await CacheMaintenance.size()
        }
        // A clear finishing, whether started here or before this page was opened again. Measured
        // twice: the URL caches can still be deleting files when the clear returns.
        .onChange(of: clearing.isRunning) { _, running in
            guard !running else { return }
            Task {
                cacheBytes = await CacheMaintenance.size()
                try? await Task.sleep(for: .seconds(1))
                cacheBytes = await CacheMaintenance.size()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                location = LocationAccess.current()
                // Back from a drive or another app: the caches have grown since.
                Task { cacheBytes = await CacheMaintenance.size() }
            }
        }
    }

    private func clearCache() {
        guard !NavigationViewModel.shared.isActive else { return }
        Task { await clearing.run() }
    }

    private var storageFooter: String {
        var lines: [String] = []
        if NavigationViewModel.shared.isActive { lines.append("Clear Cache is available once the trip ends.") }
        lines.append("Clear Cache also empties the map tiles Mapbox keeps for areas you've browsed and the indoor floor plans already fetched. Offline maps are managed in Settings → Map → Offline Maps.")
        return lines.joined(separator: " ")
    }
}

/// Location permission as iOS has it now, in words.
struct LocationAccess: Equatable {
    var status: CLAuthorizationStatus
    var precise: Bool

    /// One manager, made the first time it's read: `current()` runs for every rebuild of the
    /// page's state, and a new CLLocationManager each time is not free.
    @MainActor private static let manager = CLLocationManager()

    @MainActor static func current() -> LocationAccess {
        return LocationAccess(status: manager.authorizationStatus,
                              precise: manager.accuracyAuthorization == .fullAccuracy)
    }

    var accessTitle: String {
        switch status {
        case .authorizedAlways: "Always"
        case .authorizedWhenInUse: "While Using the App"
        case .denied: "Never"
        case .restricted: "Restricted"
        case .notDetermined: "Not Asked Yet"
        @unknown default: "Unknown"
        }
    }

    var footer: String {
        switch status {
        case .denied, .restricted:
            "Without location, Kova Maps can't show where you are, find places near you or guide a trip."
        case .notDetermined:
            "Kova Maps asks for your location the first time it needs it."
        default:
            precise
                ? "Your location centers the map, finds places near you and guides your trips. \"Always\" lets a trip keep guiding while another app is open."
                : "Precise Location is off, so the map only knows roughly where you are. Turn-by-turn directions need it on."
        }
    }
}
