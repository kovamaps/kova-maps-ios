import Foundation
import Security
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
    private static let homeOwnerKey = "com.danielguzman.waypoint.widget.homeOwner"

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
        defaults.removeObject(forKey: homeKey)
        defaults.removeObject(forKey: homeOwnerKey)
        WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
    }

    // MARK: - Links

    /// What a tap on the widget asks Kova to do. `kovamaps://home` starts directions home, so
    /// it carries a token only this app and its widget can read (the App Group): any other app
    /// can open `kovamaps://home`, and that one is confirmed first (phone) or ignored (car).
    static var driveHomeURL: URL {
        var components = URLComponents()
        components.scheme = "kovamaps"
        components.host = "home"
        if let token = linkToken() { components.queryItems = [URLQueryItem(name: "t", value: token)] }
        return components.url!
    }

    static let openURL = URL(string: "kovamaps://carplay")!

    private static let linkTokenKey = "com.danielguzman.waypoint.widget.linkToken"

    /// The App Group's link token, if the app has made one.
    static func linkToken(in defaults: UserDefaults? = UserDefaults(suiteName: appGroupID)) -> String? {
        defaults?.string(forKey: linkTokenKey).flatMap { $0.count >= 32 ? $0 : nil }
    }

    /// Makes the link token once per install (app side). Returns true when it was just made,
    /// so the widget is redrawn with a link that carries it.
    @discardableResult
    static func ensureLinkToken(in defaults: UserDefaults? = UserDefaults(suiteName: appGroupID)) -> Bool {
        guard let defaults, linkToken(in: defaults) == nil else { return false }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return false }
        defaults.set(bytes.map { String(format: "%02x", $0) }.joined(), forKey: linkTokenKey)
        WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
        return true
    }

    /// Whether a `kovamaps://home` link came from Kova's own widget: it carries the token.
    static func isTrustedDriveHome(_ url: URL, defaults: UserDefaults? = UserDefaults(suiteName: appGroupID)) -> Bool {
        guard url.scheme?.lowercased() == "kovamaps", url.host?.lowercased() == "home",
              let expected = linkToken(in: defaults),
              let given = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "t" })?.value
        else { return false }
        // Compared in full every time, so timing says nothing about how much of it matched.
        let a = Array(given.utf8), b = Array(expected.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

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
