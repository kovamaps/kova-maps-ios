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
///
/// Favorites and recents aren't touched: they live in iCloud's key-value store, and the tests
/// that change them put them back.
enum DebugFreshState {
    static let argument = "WaypointDebugFreshState"

    @MainActor
    static func applyIfRequested(defaults: UserDefaults = .standard, tripStore: ActiveTripStore = .shared) {
        guard defaults.bool(forKey: argument) else { return }
        tripStore.clear()
        for key in [Preferences.mapModeKey, MapLook.storageKey] {
            defaults.removeObject(forKey: key)
        }
    }
}
#endif
