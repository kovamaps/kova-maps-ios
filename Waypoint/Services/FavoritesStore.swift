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
        favorites.contains { Self.matches($0, result) }
    }

    /// Whether `favorite` is `result` saved. A place by its name and subtitle; a building's
    /// address by its full address or by where it is, since "100 Main St" is in every town and
    /// an address card's subtitle is empty. (Where it is also covers the geocoder writing the same
    /// address another way between two taps: two towns' Main Streets are never 100 m apart.)
    static func matches(_ favorite: FavoritePlace, _ result: SearchResult) -> Bool {
        guard favorite.title == result.title else { return false }
        guard result.isAddress || favorite.isAddress == true else { return favorite.subtitle == result.subtitle }
        guard result.isAddress, favorite.isAddress == true else { return false }
        if let saved = favorite.address, let shown = result.addressLine, saved == shown { return true }
        return CLLocation(latitude: favorite.latitude, longitude: favorite.longitude)
            .distance(from: CLLocation(latitude: result.coordinate.latitude, longitude: result.coordinate.longitude)) <= 100
    }

    func toggle(_ result: SearchResult) {
        if let index = favorites.firstIndex(where: { Self.matches($0, result) }) {
            favorites.remove(at: index)
        } else {
            favorites.append(
                FavoritePlace(
                    id: UUID(),
                    title: result.title,
                    subtitle: result.subtitle,
                    latitude: result.coordinate.latitude,
                    longitude: result.coordinate.longitude,
                    isAddress: result.isAddress ? true : nil,
                    address: result.isAddress ? result.addressLine : nil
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

    /// Makes `favorite` the Home (or Work) place, taking the role away from whichever favorite
    /// held it before. `nil` clears the role from everything.
    func setRole(_ role: FavoritePlace.Role, for favorite: FavoritePlace?) {
        for index in favorites.indices where favorites[index].role == role {
            favorites[index].role = nil
        }
        if let favorite, let index = favorites.firstIndex(where: { $0.id == favorite.id }) {
            favorites[index].role = role
        }
        save()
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
