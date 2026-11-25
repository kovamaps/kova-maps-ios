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
    private static let storageKey = "com.danielguzman.waypoint.widget.activeTrip"

    struct TripSnapshot: Codable {
        let destinationName: String
        let arrivalDate: Date
        let remainingMinutes: Int
    }

    static func publish(_ snapshot: TripSnapshot) {
        guard let defaults = UserDefaults(suiteName: appGroupID),
              let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: storageKey)
        WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
    }

    static func clear() {
        UserDefaults(suiteName: appGroupID)?.removeObject(forKey: storageKey)
        WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
    }

    private static let homeKey = "com.danielguzman.waypoint.widget.homeSaved"

    /// Whether a Home is saved, for the widget's "Drive Home" when there's no trip.
    static func setHomeSaved(_ saved: Bool) {
        guard let defaults = UserDefaults(suiteName: appGroupID), defaults.bool(forKey: homeKey) != saved else { return }
        defaults.set(saved, forKey: homeKey)
        WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
    }

    static var isHomeSaved: Bool { UserDefaults(suiteName: appGroupID)?.bool(forKey: homeKey) ?? false }

    /// What a tap on the widget asks Kova to do. Handled by the car's screen (CarPlay) and
    /// ignored by the phone's.
    static let driveHomeURL = URL(string: "kovamaps://home")!
    static let openURL = URL(string: "kovamaps://carplay")!

    /// How long past its arrival time a trip still shows (traffic, a last stop, parking).
    static let staleAfterArrival: TimeInterval = 30 * 60

    static func currentSnapshot() -> TripSnapshot? {
        guard let defaults = UserDefaults(suiteName: appGroupID),
              let data = defaults.data(forKey: storageKey),
              let snapshot = try? JSONDecoder().decode(TripSnapshot.self, from: data) else { return nil }
        // A trip whose app was killed or crashed never calls `clear()`, so the widget would show
        // its destination forever. Long past its arrival time, it's over.
        guard snapshot.arrivalDate > Date.now.addingTimeInterval(-staleAfterArrival) else { return nil }
        return snapshot
    }
}
