import AppIntents
import CoreLocation
import Foundation
import MapKit

/// Siri and Shortcuts entry points.
///
/// Apple Maps answers "directions to work" from anywhere in the system; without these the app was
/// only reachable by opening it. Each intent opens the app and hands off to the same routing path
/// the UI uses, rather than duplicating logic.
struct GetDirectionsIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Directions"
    static let description = IntentDescription("Start directions to a place in Kova Maps.")
    /// Routing needs the map, so this always brings the app forward.
    static let openAppWhenRun: Bool = true

    @Parameter(title: "Destination", requestValueDialog: "Where do you want to go?")
    var destination: String

    @MainActor
    func perform() async throws -> some IntentResult {
        PendingIntent.shared.request = .directions(query: destination)
        return .result()
    }
}

/// "Take me home" — the one phrase people actually say to a maps app. Refused with a spoken
/// reason when no Home is saved, rather than opening the app to a map that then does nothing.
struct GoHomeIntent: AppIntent {
    static let title: LocalizedStringResource = "Take Me Home"
    static let description = IntentDescription("Start directions to your saved Home in Kova Maps.")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        try ShortcutIntent.request(.home)
        return .result()
    }
}

struct GoToWorkIntent: AppIntent {
    static let title: LocalizedStringResource = "Go to Work"
    static let description = IntentDescription("Start directions to your saved Work in Kova Maps.")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        try ShortcutIntent.request(.work)
        return .result()
    }
}

struct FindMyCarIntent: AppIntent {
    static let title: LocalizedStringResource = "Find My Car"
    static let description = IntentDescription("Show where Kova Maps last saw you park.")
    static let openAppWhenRun: Bool = true

    struct NotParked: Error, CustomLocalizedStringResourceConvertible {
        var localizedStringResource: LocalizedStringResource {
            "Kova Maps hasn't seen you park yet. It remembers your spot when a drive ends."
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard ParkedCarStore.shared.parkedCar != nil else { throw NotParked() }
        PendingIntent.shared.request = .parkedCar
        return .result()
    }
}

enum ShortcutIntent {
    struct NotSet: Error, CustomLocalizedStringResourceConvertible {
        let role: FavoritePlace.Role
        var localizedStringResource: LocalizedStringResource {
            "Set \(role.title) first: in Kova Maps, open your profile and choose a saved place."
        }
    }

    @MainActor
    static func request(_ role: FavoritePlace.Role, favorites: FavoritesStore = FavoritesStore()) throws {
        guard favorites.favorite(with: role) != nil else { throw NotSet(role: role) }
        PendingIntent.shared.request = .shortcut(role)
    }
}

/// The widget's Drive Home (`DriveHomeIntent`), run in the app. With the car's screen connected
/// the trip home is offered there, as the Dashboard card's Home button does; otherwise the
/// phone starts directions, as "Take me home" does.
enum DriveHome {
    @MainActor
    static func start(favorites: FavoritesStore = FavoritesStore()) throws {
        guard let home = favorites.favorite(with: .home) else { throw ShortcutIntent.NotSet(role: .home) }
        if CarScreen.shared.isConnected {
            CarDashboardShortcut.post(.place(home.coordinate, name: "Home"))
        } else {
            PendingIntent.shared.request = .shortcut(.home)
        }
    }
}

struct SearchNearbyIntent: AppIntent {
    static let title: LocalizedStringResource = "Search Nearby"
    static let description = IntentDescription("Search for places near you in Kova Maps.")
    static let openAppWhenRun: Bool = true

    @Parameter(title: "Search", requestValueDialog: "What are you looking for?")
    var query: String

    @MainActor
    func perform() async throws -> some IntentResult {
        PendingIntent.shared.request = .search(query: query)
        return .result()
    }
}

/// Handed from an intent to `MapScreen`, which picks it up on the next appearance. The intent
/// itself can't drive the UI directly — it runs before the scene is necessarily ready.
@Observable
@MainActor
final class PendingIntent {
    static let shared = PendingIntent()

    enum Request: Equatable {
        case search(query: String)
        case directions(query: String)
        case shortcut(FavoritePlace.Role)
        case parkedCar
    }

    var request: Request?

    private init() {}
}

struct WaypointShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: GetDirectionsIntent(),
            // Only AppEntity/AppEnum parameters can be interpolated into a phrase, so the
            // destination is asked for via `requestValueDialog` instead of spoken inline.
            phrases: [
                "Get directions with \(.applicationName)",
                "Directions with \(.applicationName)",
                "Navigate with \(.applicationName)"
            ],
            shortTitle: "Directions",
            systemImageName: "arrow.triangle.turn.up.right.circle.fill"
        )
        AppShortcut(
            intent: GoHomeIntent(),
            phrases: [
                "Take me home with \(.applicationName)",
                "Go home with \(.applicationName)",
                "Directions home with \(.applicationName)"
            ],
            shortTitle: "Home",
            systemImageName: "house.fill"
        )
        AppShortcut(
            intent: GoToWorkIntent(),
            phrases: [
                "Take me to work with \(.applicationName)",
                "Go to work with \(.applicationName)"
            ],
            shortTitle: "Work",
            systemImageName: "briefcase.fill"
        )
        AppShortcut(
            intent: FindMyCarIntent(),
            phrases: [
                "Where did I park with \(.applicationName)",
                "Find my car with \(.applicationName)"
            ],
            shortTitle: "Find My Car",
            systemImageName: "car.fill"
        )
        AppShortcut(
            intent: SearchNearbyIntent(),
            phrases: [
                "Search with \(.applicationName)",
                "Find a place with \(.applicationName)"
            ],
            shortTitle: "Search",
            systemImageName: "magnifyingglass"
        )
    }
}
