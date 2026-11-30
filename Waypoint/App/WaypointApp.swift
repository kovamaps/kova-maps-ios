import GoogleSignIn
import MapboxCommon
import SwiftUI

@main
struct WaypointApp: App {
    @Environment(\.scenePhase) private var scenePhase
    /// Registering this here (rather than lazily on first `.shared` access somewhere deep in the
    /// view hierarchy) guarantees MetricKit's subscriber is attached as early in the process
    /// lifecycle as possible, and that the "dirty until proven clean" flag for this launch gets
    /// set immediately.
    private let crashReporting = CrashReportingService.shared
    private let network = NetworkMonitor.shared

    init() {
        Preferences.migrate()
        // Quitting while running in the background ends in UIKit's exit(), whose destructors
        // race Mapbox's worker threads (the crash seen after ending a drive; see `ProcessExit`).
        ProcessExit.install()
        // Mapbox keeps downloaded tiles on disk in a shared tile store, 50 MB by default — about
        // one borough at street zoom, so panning back to a neighbourhood from yesterday
        // re-downloaded it and drew blank tiles first. 500 MB keeps a city's worth warm across
        // launches; it lives in Caches-equivalent storage the system can reclaim.
        // Less on a phone that is nearly full; see `DeviceCapacity`.
        let quota = DeviceCapacity.tileStoreQuotaBytes(freeBytes: DeviceCapacity.freeStorageBytes)
        TileStore.default.setOptionForKey(TileStoreOptions.diskQuota, value: quota)
    }

    var body: some Scene {
        WindowGroup {
            HomeTabView()
                // Kova Tower's maintenance and update gates, announcement banner and messages.
                .remoteControls()
                #if DEBUG
                .background { if DebugDeviceSize.size != nil { DebugDeviceSizeInstaller() } }
                #endif
                // Google's sign-in sheet redirects back into the app through this URL scheme
                // (see GOOGLE_IOS_URL_SCHEME in Secrets.xcconfig) rather than a completion handler.
                .onOpenURL { url in
                    // Kova's own links. "home" (the widget's Drive Home, tapped on the phone)
                    // opens directions home, as the Siri shortcut does; the rest only bring
                    // the car's screen forward and mean nothing here.
                    if url.scheme == "kovamaps" {
                        if url.host == "home" { PendingIntent.shared.request = .shortcut(.home) }
                        return
                    }
                    GIDSignIn.sharedInstance.handle(url)
                }
                // Feedback that couldn't be sent earlier goes out on launch and whenever the
                // network comes back.
                .task { await FeedbackService.shared.flushQueue() }
                .onChange(of: network.isConnected) { _, connected in
                    if connected { Task { await FeedbackService.shared.flushQueue() } }
                }
                .onReceive(NotificationCenter.default.publisher(for: .feedbackShake)) { note in
                    if let window = note.object as? UIWindow { ShakeToReport.present(from: window) }
                }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                crashReporting.markCleanShutdown()
                // Caches batch their writes on a short timer; make sure the last one lands
                // before the process is suspended rather than being dropped.
                Task { await DiskCacheRegistry.flushAll() }
            }
        }
    }
}
