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

    init() {
        // Mapbox keeps downloaded tiles on disk in a shared tile store, 50 MB by default — about
        // one borough at street zoom, so panning back to a neighbourhood from yesterday
        // re-downloaded it and drew blank tiles first. 500 MB keeps a city's worth warm across
        // launches; it lives in Caches-equivalent storage the system can reclaim.
        TileStore.default.setOptionForKey(TileStoreOptions.diskQuota, value: 500 * 1024 * 1024)
    }

    var body: some Scene {
        WindowGroup {
            HomeTabView()
                .fontDesign(.rounded)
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
