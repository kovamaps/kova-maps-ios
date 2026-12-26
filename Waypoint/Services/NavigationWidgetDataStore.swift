import Foundation
import WidgetKit

/// Persists the active trip's destination/ETA into the shared App Group container so the home
/// screen widget's `TimelineProvider` — running in its own extension process, with no access to
/// the app's in-memory state — can read it. Shared between the main app (writes via `publish`/
/// `clear`) and the widget extension (reads via `currentSnapshot`); this file is compiled into
/// both targets. `reloadTimelines` asks WidgetKit to redraw immediately rather than waiting for
/// the widget's own timeline policy, so the home screen updates within moments of a real change.
enum NavigationWidgetDataStore {
    static let appGroupID = "group.com.danielguzman.waypoint.mapbox"
    static let widgetKind = "NextDestinationWidget"
    /// v2: no destination name. The App Group is readable by the widget extension and outlives
    /// a sign-out until the app clears it, so it holds only what the widget shows (the arrival
    /// time). v1 (with the name) is deleted at launch (`setOwner`).
    private static let storageKey = "com.danielguzman.waypoint.widget.activeTrip.v2"
    private static let legacyStorageKey = "com.danielguzman.waypoint.widget.activeTrip"

    struct TripSnapshot: Codable {
        let arrivalDate: Date
        let remainingMinutes: Int
        /// Whose trip it is (`owner` when it was published). Shown only while that is still who
        /// the app has open; a trip from before owners were recorded is not shown at all.
        var owner: String?
    }

    // MARK: - Owner

    private static let ownerKey = "com.danielguzman.waypoint.widget.owner"
    private static let homeOwnerKey = "com.danielguzman.waypoint.widget.homeOwner"

    /// Whose places the app has open, and which session of theirs: `"<who>|<session>"`, where
    /// `<who>` is `"guest"` or `"account.<id>"` (`UserDataScope.widgetOwner`) and `<session>` is
    /// new on every sign-in or sign-out. The app sets it at launch (keeping the session when
    /// it's still the same person) and before every sign-in or sign-out takes effect
    /// (`newSession`), so a trip or Home published under any earlier session stops showing at
    /// once, even if clearing it never ran (the app killed mid sign-out, a trip left over from
    /// before signing in), and even for the same account signing in again.
    static func setOwner(_ owner: String, newSession: Bool,
                         defaults: UserDefaults? = UserDefaults(suiteName: appGroupID)) {
        guard let defaults else { return }
        defaults.removeObject(forKey: legacyStorageKey)
        let current = defaults.string(forKey: ownerKey)
        if !newSession, let current, Self.who(current) == owner { return }
        defaults.set("\(owner)|\(UUID().uuidString.lowercased())", forKey: ownerKey)
        WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
    }

    /// The person half of an owner token.
    static func who(_ token: String) -> String {
        token.split(separator: "|", maxSplits: 1).first.map(String.init) ?? token
    }

    /// The current owner token (`setOwner`), or nil before the app has set one.
    static func owner(in defaults: UserDefaults? = UserDefaults(suiteName: appGroupID)) -> String? {
        defaults?.string(forKey: ownerKey).flatMap { $0.contains("|") ? $0 : nil }
    }

    static func publish(_ snapshot: TripSnapshot, defaults: UserDefaults? = UserDefaults(suiteName: appGroupID)) {
        guard let defaults, let owner = owner(in: defaults) else { return }
        var owned = snapshot
        owned.owner = owner
        guard let data = try? JSONEncoder().encode(owned) else { return }
        // A trip publishes every 20 s or so, mostly with the same minute to show. What is stored
        // is always the latest; WidgetKit is only asked to draw when the widget would differ.
        // (Another session's trip, or a stale one, reads as none, so this one is drawn.)
        let shown = currentSnapshot(defaults: defaults)
        defaults.set(data, forKey: storageKey)
        guard shown.map({ looksTheSame($0, owned) }) != true else { return }
        WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
    }

    /// Whether the widget would draw two trips alike: the arrival to the minute, and the minutes.
    static func looksTheSame(_ a: TripSnapshot, _ b: TripSnapshot) -> Bool {
        func minute(_ date: Date) -> Double { (date.timeIntervalSinceReferenceDate / 60).rounded(.down) }
        return a.owner == b.owner && a.remainingMinutes == b.remainingMinutes
            && minute(a.arrivalDate) == minute(b.arrivalDate)
    }

    static func clear() {
        UserDefaults(suiteName: appGroupID)?.removeObject(forKey: storageKey)
        UserDefaults(suiteName: appGroupID)?.removeObject(forKey: legacyStorageKey)
        WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
    }

    private static let homeKey = "com.danielguzman.waypoint.widget.homeSaved"

    /// Whether a Home is saved, for the widget's "Drive Home" when there's no trip.
    static func setHomeSaved(_ saved: Bool, defaults: UserDefaults? = UserDefaults(suiteName: appGroupID)) {
        guard let defaults else { return }
        let owner = owner(in: defaults)
        guard defaults.bool(forKey: homeKey) != saved || defaults.string(forKey: homeOwnerKey) != owner else { return }
        defaults.set(saved, forKey: homeKey)
        defaults.set(owner, forKey: homeOwnerKey)
        WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
    }

    /// Only the Home of whoever the app has open (see `setOwner`).
    static func isHomeSaved(defaults: UserDefaults? = UserDefaults(suiteName: appGroupID)) -> Bool {
        guard let defaults, let owner = owner(in: defaults) else { return false }
        return defaults.bool(forKey: homeKey) && defaults.string(forKey: homeOwnerKey) == owner
    }

    /// Everything the widget shows for whoever is signed in: the trip and the Drive Home flag.
    /// Cleared on sign-out and account deletion, so the next person (or the guest) doesn't see
    /// them; the guest's own Home is published again by `FavoritesStore` right after.
    static func clearAll() {
        guard let defaults = UserDefaults(suiteName: appGroupID) else { return }
        defaults.removeObject(forKey: storageKey)
        defaults.removeObject(forKey: legacyStorageKey)
        defaults.removeObject(forKey: homeKey)
        defaults.removeObject(forKey: homeOwnerKey)
        WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
    }

    // MARK: - Links

    /// A tap on the widget's trip: only brings Kova forward. Drive Home is an App Intent
    /// (`DriveHomeIntent`), not a link: a `kovamaps://` URL can be opened by any app (and
    /// another app can register the same scheme), so no link starts a trip without a yes.
    static let openURL = URL(string: "kovamaps://carplay")!

    /// How long past its arrival time a trip still shows (traffic, a last stop, parking).
    static let staleAfterArrival: TimeInterval = 30 * 60

    static func currentSnapshot(defaults: UserDefaults? = UserDefaults(suiteName: appGroupID)) -> TripSnapshot? {
        guard let defaults,
              let data = defaults.data(forKey: storageKey),
              let snapshot = try? JSONDecoder().decode(TripSnapshot.self, from: data) else { return nil }
        // Someone else's trip: signed out, or into another account, since it was published.
        guard let owner = owner(in: defaults), snapshot.owner == owner else { return nil }
        // A trip whose app was killed or crashed never calls `clear()`, so the widget would show
        // its destination forever. Long past its arrival time, it's over.
        guard snapshot.arrivalDate > Date.now.addingTimeInterval(-staleAfterArrival) else { return nil }
        return snapshot
    }
}
