import CoreLocation
import Foundation
import Observation

/// Backed by `NSUbiquitousKeyValueStore` rather than `UserDefaults` so favorites show up on a
/// user's other devices — the whole list is well under its 1MB/1024-key ceiling, so one JSON
/// blob under one key is simpler than a CloudKit record per favorite. iCloud KV storage is
/// last-write-wins per key, not a per-item merge: if two devices edit favorites while offline,
/// whichever syncs second overwrites the other's changes to this list. Acceptable for a list
/// people edit from one phone at a time; a real merge would need CloudKit.
@Observable
final class FavoritesStore {
    private(set) var favorites: [FavoritePlace] = []

    /// Fires after every local edit, including ones applied by `load()` from an external iCloud
    /// change — a sync coordinator listens here to push. Not fired by `applySynced`, since that
    /// data just came *from* the coordinator and re-pushing it would be a no-op round trip.
    var onChange: (() -> Void)?

    private let defaultsKey = "com.danielguzman.waypoint.favorites"
    private let store: KeyValueStore

    init(store: KeyValueStore = NSUbiquitousKeyValueStore.default) {
        self.store = store
        load()
        if let ubiquitousStore = store as? NSUbiquitousKeyValueStore {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(externalChange),
                name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                object: ubiquitousStore
            )
            ubiquitousStore.synchronize()
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func externalChange() {
        load()
    }

    func isFavorite(_ result: SearchResult) -> Bool {
        favorites.contains { $0.title == result.title && $0.subtitle == result.subtitle }
    }

    func toggle(_ result: SearchResult) {
        if let index = favorites.firstIndex(where: { $0.title == result.title && $0.subtitle == result.subtitle }) {
            favorites.remove(at: index)
        } else {
            favorites.append(
                FavoritePlace(
                    id: UUID(),
                    title: result.title,
                    subtitle: result.subtitle,
                    latitude: result.coordinate.latitude,
                    longitude: result.coordinate.longitude
                )
            )
        }
        save()
    }

    func remove(_ favorite: FavoritePlace) {
        favorites.removeAll { $0.id == favorite.id }
        save()
    }

    /// Home first, then Work, then everything else in the order it was saved — the order Apple
    /// Maps shows them in, so the two places people go most are never scrolled off the row.
    var orderedFavorites: [FavoritePlace] {
        favorites.sorted { lhs, rhs in
            let l = lhs.role.map { $0 == .home ? 0 : 1 } ?? 2
            let r = rhs.role.map { $0 == .home ? 0 : 1 } ?? 2
            return l < r
        }
    }

    func favorite(with role: FavoritePlace.Role) -> FavoritePlace? {
        favorites.first { $0.role == role }
    }

    /// Two places closer than this are the same place. Labels never decide it: two branches of
    /// a chain, or "Home" typed for two houses, share a title but are miles apart.
    static let samePlaceMeters = 50.0

    /// The other role `favorite` already holds, which `setRole(_:for:)` would take from it.
    /// The picker asks before doing that, instead of silently clearing Work to set Home.
    func conflictingRole(setting role: FavoritePlace.Role, on favorite: FavoritePlace) -> FavoritePlace.Role? {
        guard let held = favorites.first(where: { $0.id == favorite.id })?.role, held != role else { return nil }
        return held
    }

    /// Makes `favorite` the Home (or Work) place, taking the role away from whichever favorite
    /// held it before. `nil` clears the role from everything. A favorite that holds the other
    /// role loses it (the picker confirms first; see `conflictingRole`). An entry the picker
    /// made for the old holder, with nothing else customised on it, is removed with its role.
    func setRole(_ role: FavoritePlace.Role, for favorite: FavoritePlace?) {
        for index in favorites.indices where favorites[index].role == role && favorites[index].id != favorite?.id {
            favorites[index].role = nil
        }
        if let favorite, let index = favorites.firstIndex(where: { $0.id == favorite.id }) {
            favorites[index].role = role
        }
        favorites.removeAll { $0.role == nil && $0.addedForRole == true && $0.customTitle == nil && $0.emoji == nil && $0.colorHex == nil }
        save()
    }

    /// Sets Home (or Work) to an address picked straight from Settings, as Apple Maps does. An
    /// existing favorite within `samePlaceMeters` is reused, unless it already holds the other
    /// role: Home and Work at one address then stay two entries, so neither is lost. Otherwise
    /// the place is saved as a new favorite, so it syncs through iCloud and shows in CarPlay.
    @discardableResult
    func setRole(_ role: FavoritePlace.Role, title: String, subtitle: String, latitude: Double, longitude: Double) -> FavoritePlace {
        let target = CLLocation(latitude: latitude, longitude: longitude)
        let existing = favorites
            .filter { $0.role == nil || $0.role == role }
            .map { ($0, CLLocation(latitude: $0.latitude, longitude: $0.longitude).distance(from: target)) }
            .filter { $0.1 <= Self.samePlaceMeters }
            .min { $0.1 < $1.1 }?.0
        var place = existing ?? FavoritePlace(id: UUID(), title: title, subtitle: subtitle, latitude: latitude, longitude: longitude)
        if existing == nil {
            place.addedForRole = true
            favorites.append(place)
        }
        setRole(role, for: place)
        return favorites.first { $0.id == place.id } ?? place
    }

    /// Applies a rename and/or custom emoji/color from the edit sheet. `title` empty or
    /// unchanged from the original clears the override rather than storing a redundant copy.
    func update(_ favorite: FavoritePlace, title: String, emoji: String?, colorHex: String?, role: FavoritePlace.Role? = nil) {
        guard let index = favorites.firstIndex(where: { $0.id == favorite.id }) else { return }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        favorites[index].customTitle = (trimmedTitle.isEmpty || trimmedTitle == favorites[index].title) ? nil : trimmedTitle
        favorites[index].emoji = emoji
        favorites[index].colorHex = colorHex
        if let role {
            for other in favorites.indices where other != index && favorites[other].role == role {
                favorites[other].role = nil
            }
        }
        favorites[index].role = role
        save()
    }

    /// Applies a snapshot pulled from a sync backend, bypassing `save()` so it doesn't turn
    /// straight around and push right back to where it came from.
    func applySynced(_ synced: [FavoritePlace]) {
        favorites = synced
        writeToStore()
    }

    private func load() {
        guard let data = store.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([FavoritePlace].self, from: data) else {
            // Nothing saved (or signed out of iCloud): no Home for the widget to offer.
            publishHomeForWidget()
            return
        }
        favorites = decoded
        SpotlightIndexer.index(favorites)
        publishHomeForWidget()
    }

    private func save() {
        writeToStore()
        onChange?()
    }

    private func writeToStore() {
        guard let data = try? JSONEncoder().encode(favorites) else { return }
        store.set(data, forKey: defaultsKey)
        (store as? NSUbiquitousKeyValueStore)?.synchronize()
        // Keeps system search in step with adds, renames and deletions.
        SpotlightIndexer.index(favorites)
        publishHomeForWidget()
    }

    /// The widget (on the phone and in CarPlay) offers "Drive Home" when there's no trip, so it
    /// needs to know whether a Home is saved; it lives in its own process.
    private func publishHomeForWidget() {
        NavigationWidgetDataStore.setHomeSaved(favorite(with: .home) != nil)
    }
}
