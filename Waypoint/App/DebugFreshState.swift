#if DEBUG
import Foundation

/// `-WaypointDebugFreshState YES`: each launch starts from the state a fresh install would, so
/// one UI test can't leave anything behind for the next. Every UI test launches with it
/// (`XCUIApplication.underTest()`). Debug builds only.
///
/// What it drops is what a test leaves behind that a later launch acts on:
/// - the trip in progress. A test that starts navigation ends when the app is terminated
///   mid-trip, and the next launch opened on "Resume Trip?" over whatever that test meant to tap.
/// - the map mode and map light, which the Map Modes card writes.
/// - the signed-out favorites and recents. Those live in iCloud's key-value store, so a test that
///   failed before putting back a place it starred left it in the owner's iCloud, on every
///   device. Under the flag they live in `userDataSuite`, on this device only, emptied at each
///   launch (`UserDataLocation.live`).
///
/// A signed-in account's copy is left where it is: it already stays on the device, and an empty
/// stand-in would reach the server as every place deleted. UI tests run signed out.
enum DebugFreshState {
    static let argument = "WaypointDebugFreshState"
    /// Where signed-out favorites and recents go under the flag instead of iCloud.
    static let userDataSuite = "com.danielguzman.waypoint.debugFreshState.userData"

    /// The stand-in for iCloud's key-value store when the app was launched with the flag.
    /// `UserDefaults` is documented thread-safe; the SDK just doesn't mark it `Sendable`.
    nonisolated(unsafe) static let userDataStore: UserDefaults? = {
        guard UserDefaults.standard.bool(forKey: argument) else { return nil }
        return UserDefaults(suiteName: userDataSuite)
    }()

    @MainActor
    static func applyIfRequested(defaults: UserDefaults = .standard, tripStore: ActiveTripStore = .shared,
                                 userDataSuite: String = userDataSuite) {
        guard defaults.bool(forKey: argument) else { return }
        tripStore.clear()
        for key in [Preferences.mapModeKey, MapLook.storageKey] {
            defaults.removeObject(forKey: key)
        }
        defaults.removePersistentDomain(forName: userDataSuite)
    }
}
#endif
