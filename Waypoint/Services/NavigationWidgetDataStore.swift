import Foundation
import WidgetKit

/// Persists the active trip's destination/ETA into the shared App Group container so the home
/// screen widget's `TimelineProvider` — running in its own extension process, with no access to
/// the app's in-memory state — can read it. Shared between the main app (writes via `publish`/
/// `clear`) and the widget extension (reads via `currentSnapshot`); this file is compiled into
/// both targets. `reloadTimelines` asks WidgetKit to redraw immediately rather than waiting for
/// the widget's own timeline policy, so the home screen updates within moments of a real change.
enum NavigationWidgetDataStore {
    static let appGroupID = "group.com.danielguzman.waypoint"
    static let widgetKind = "NextDestinationWidget"
    private static let storageKey = "com.danielguzman.waypoint.widget.activeTrip"

    struct TripSnapshot: Codable {
        let destinationName: String
        let arrivalDate: Date
        let remainingMinutes: Int
        /// Whose trip it is (`owner` when it was published). Shown only while that is still who
        /// the app has open; a trip from before owners were recorded is not shown at all.
        var owner: String?
    }

    // MARK: - Owner

    private static let ownerKey = "com.danielguzman.waypoint.widget.owner"

    /// Whose places the app has open: `"guest"`, or `"account.<id>"` (`UserDataScope.widgetOwner`).
    /// The app sets it at launch and before every sign-in or sign-out takes effect, so whatever
    /// the widget still holds for someone else stops showing at once, even if clearing it never
    /// ran (the app killed mid sign-out, a trip left over from before signing in).
    static func setOwner(_ owner: String, defaults: UserDefaults? = UserDefaults(suiteName: appGroupID)) {
        guard let defaults, defaults.string(forKey: ownerKey) != owner else { return }
        defaults.set(owner, forKey: ownerKey)
        WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
    }

    static func owner(in defaults: UserDefaults? = UserDefaults(suiteName: appGroupID)) -> String? {
        defaults?.string(forKey: ownerKey)
    }

    static func publish(_ snapshot: TripSnapshot, defaults: UserDefaults? = UserDefaults(suiteName: appGroupID)) {
        guard let defaults, let owner = owner(in: defaults) else { return }
        var owned = snapshot
        owned.owner = owner
        guard let data = try? JSONEncoder().encode(owned) else { return }
        defaults.set(data, forKey: storageKey)
        WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
    }

    static func clear() {
        UserDefaults(suiteName: appGroupID)?.removeObject(forKey: storageKey)
        WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
    }

    /// Everything the widget shows for whoever is signed in: the trip. Cleared on sign-out and
    /// account deletion, so the next person (or the guest) doesn't see it.
    static func clearAll() {
        clear()
    }

    static func currentSnapshot(defaults: UserDefaults? = UserDefaults(suiteName: appGroupID)) -> TripSnapshot? {
        guard let defaults,
              let data = defaults.data(forKey: storageKey),
              let snapshot = try? JSONDecoder().decode(TripSnapshot.self, from: data) else { return nil }
        // Someone else's trip: signed out, or into another account, since it was published.
        guard let owner = owner(in: defaults), snapshot.owner == owner else { return nil }
        return snapshot
    }
}
