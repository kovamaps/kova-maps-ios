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

    /// A `kovamaps://home` link that didn't come from Kova's own widget, waiting for a yes.
    @State private var confirmsDriveHome = false

    init() {
        #if DEBUG
        DebugBench.begin()
        // UI tests: forget what the previous test left (see `DebugFreshState`).
        DebugFreshState.applyIfRequested()
        #endif
        Preferences.migrate()
        // Before any favorites or recents store opens: moves a signed-in person's places to
        // their own copy (see `UserDataScope`).
        UserDataVault.migrateIfNeeded()
        // Whose trip and Home the widget may show (see `NavigationWidgetDataStore.setOwner`).
        NavigationWidgetDataStore.setOwner(UserDataScope.current.widgetOwner, newSession: false)
        // No trip runs yet: a turn or exit reminder left by a killed run is stale.
        NavigationNotificationService.shared.clearLeftovers()
        ForegroundNotificationPresenter.install()
        // Under memory pressure, caches whose files are current drop their copy in memory.
        CacheMemoryWarning.install()
        // Location-bearing files are kept encrypted until the phone's first unlock.
        FileProtection.protectAppDirectories()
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
                .task { LiveETA.shared.resume() }
                .onReceive(NotificationCenter.default.publisher(for: UserDataScope.didChange)) { _ in
                    LiveETA.shared.stop()
                }
                // Kova Tower's maintenance and update gates, announcement banner and messages.
                .remoteControls()
                #if DEBUG
                .background { if DebugDeviceSize.size != nil { DebugDeviceSizeInstaller() } }
                #endif
                // Google's sign-in sheet redirects back into the app through this URL scheme
                // (see GOOGLE_IOS_URL_SCHEME in Secrets.xcconfig) rather than a completion handler.
                .onOpenURL { url in
                    switch KovaLink.phoneAction(for: url) {
                    case .confirmDriveHome: confirmsDriveHome = true
                    case .ignore: break
                    case .notKova: GIDSignIn.sharedInstance.handle(url)
                    }
                }
                // Feedback that couldn't be sent earlier goes out on launch and whenever the
                // network comes back.
                .task { await FeedbackService.shared.flushQueue() }
                .onChange(of: network.isConnected) { _, connected in
                    if connected {
                        LiveETA.shared.resume()
                        Task { await FeedbackService.shared.flushQueue() }
                        Task { await VenueDirectory.shared.refreshIfNeeded() }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .feedbackShake)) { note in
                    if let window = note.object as? UIWindow { ShakeToReport.present(from: window) }
                }
                .alert("Get directions home?", isPresented: $confirmsDriveHome) {
                    Button("Directions") { PendingIntent.shared.request = .shortcut(.home) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("A link asked Kova Maps to start directions to your Home.")
                }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active { LiveETA.shared.resume() }
            if newPhase == .background {
                crashReporting.markCleanShutdown()
                // Caches batch their writes on a short timer; make sure the last one lands
                // before the process is suspended rather than being dropped.
                CacheFlush.run()
            }
        }
    }
}

/// What the phone does with a link it's opened with.
enum KovaLink {
    enum PhoneAction: Equatable {
        /// `kovamaps://home`: asks "Get directions home?" first. Any app can open this link (and
        /// any app can register the scheme), so it never starts routing on its own; Kova's widget
        /// uses an App Intent (`DriveHomeIntent`) instead.
        case confirmDriveHome
        /// Another `kovamaps://` link: only brings the car's screen forward; nothing here.
        case ignore
        /// Not Kova's (Google Sign-In's redirect).
        case notKova
    }

    static func phoneAction(for url: URL) -> PhoneAction {
        guard url.scheme?.lowercased() == "kovamaps" else { return .notKova }
        return url.host?.lowercased() == "home" ? .confirmDriveHome : .ignore
    }
}

/// Lets every disk cache already saved to disk give its memory back on a memory warning
/// (`DiskCacheRegistry.unloadClean()`). Installed from the app's start-up rather than a view, so
/// it also runs while only CarPlay is on screen. Writes nothing: a warning is no time for disk
/// work, and a cache with unsaved changes keeps them.
@MainActor
enum CacheMemoryWarning {
    private static var observer: NSObjectProtocol?

    static func install() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { _ in
            Task { await DiskCacheRegistry.unloadClean() }
        }
    }
}

/// Expiration and normal completion can race. End the assertion only once.
@MainActor
private final class CacheFlush {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    static func run() {
        let flush = CacheFlush()
        flush.identifier = UIApplication.shared.beginBackgroundTask(withName: "Flush caches") {
            flush.finish()
        }
        Task {
            await DiskCacheRegistry.flushAll()
            flush.finish()
        }
    }

    private func finish() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
