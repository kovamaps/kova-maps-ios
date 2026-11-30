import Foundation
import OSLog
import UIKit

/// How the app ends when iOS asks it to quit while it is still running.
///
/// A suspended app is simply killed. An app still running in the background — Kova during a
/// drive (background location), and always while a car screen is connected — is told
/// `willTerminate` and then UIKit calls `exit()`. `exit()` runs every thread's thread-local
/// destructors, among them MapboxCommon's run-loop source for the main thread, while Mapbox's
/// worker threads are still running. A worker that signals the freed source aborts the process
/// (`_CFAssertMismatchedTypeID` in `CFRunLoopSourceSignal` on `com.mapbox.threadpool`, no app
/// frames). Ending the route and then swiping Kova away hit exactly that, and it read as a crash
/// on End Route. Every such report on this Mac is the same race at a test host's `exit()`.
///
/// Nothing is left to do by then but our own last writes, so they are made and the process
/// ends with `_exit`, which skips the destructors. The same with or without a car connected.
enum ProcessExit {
    /// How long the last cache writes may take; UIKit allows a few seconds in all.
    static let flushTimeout: TimeInterval = 1.5

    @MainActor private static var observer: NSObjectProtocol?

    /// Call once, at launch.
    @MainActor
    static func install() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                finish(carConnected: CarScreen.shared.isConnected,
                       markClean: { CrashReportingService.shared.markCleanShutdown() },
                       flush: flushCaches,
                       terminate: { _exit($0) })
            }
        }
    }

    /// The work done on `willTerminate`, in order: the clean-shutdown mark (so the next launch
    /// doesn't report a crash), the caches' last writes, then the process ends with status 0.
    /// `terminate` is `_exit` in the app and a recorder in tests.
    static func finish(carConnected: Bool, markClean: () -> Void, flush: () -> Void,
                       terminate: (Int32) -> Void) {
        Logger(subsystem: "com.danielguzman.waypoint", category: "Lifecycle")
            .notice("Terminating (car connected: \(carConnected, privacy: .public))")
        markClean()
        flush()
        // `_exit` skips the preferences daemon's last sync too; ask for it first.
        UserDefaults.standard.synchronize()
        terminate(0)
    }

    /// Runs the async cache flush from the main thread with a deadline: a flusher that needs
    /// the main actor would otherwise wait on this very thread forever.
    private static func flushCaches() {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await DiskCacheRegistry.flushAll()
            done.signal()
        }
        _ = done.wait(timeout: .now() + flushTimeout)
    }
}
