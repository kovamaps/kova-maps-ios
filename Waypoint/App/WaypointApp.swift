import GoogleSignIn
import SwiftUI

@main
struct WaypointApp: App {
    @Environment(\.scenePhase) private var scenePhase
    /// Registering this here (rather than lazily on first `.shared` access somewhere deep in the
    /// view hierarchy) guarantees MetricKit's subscriber is attached as early in the process
    /// lifecycle as possible, and that the "dirty until proven clean" flag for this launch gets
    /// set immediately.
    private let crashReporting = CrashReportingService.shared

    init() {
        // Before any favorites or recents store opens: moves a signed-in person's places to
        // their own copy (see `UserDataScope`).
        UserDataVault.migrateIfNeeded()
        // Location-bearing files are kept encrypted until the phone's first unlock.
        FileProtection.protectAppDirectories()
    }

    var body: some Scene {
        WindowGroup {
            MapScreen()
                // Google's sign-in sheet redirects back into the app through this URL scheme
                // (see GOOGLE_IOS_URL_SCHEME in Secrets.xcconfig) rather than a completion handler.
                .onOpenURL { url in
                    GIDSignIn.sharedInstance.handle(url)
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
