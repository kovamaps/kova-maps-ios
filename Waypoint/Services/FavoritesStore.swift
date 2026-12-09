import CoreLocation
import Foundation
import Observation

/// Signed out, backed by `NSUbiquitousKeyValueStore` rather than `UserDefaults` so favorites show
/// up on a user's other devices — the whole list is well under its 1MB/1024-key ceiling, so one
/// JSON blob under one key is simpler than a CloudKit record per favorite. iCloud KV storage is
/// last-write-wins per key, not a per-item merge. Signed in, each account has its own copy on
/// this device and the server sync carries it (see `UserDataScope`).
@Observable
final class FavoritesStore {
    private(set) var favorites: [FavoritePlace] = []

    /// Fires after every local edit, including ones applied by `load()` from an external iCloud
    /// change — a sync coordinator listens here to push. Not fired by `applySynced`, since that
    /// data just came *from* the coordinator and re-pushing it would be a no-op round trip.
    var onChange: (() -> Void)?

    private let location: UserDataLocation
    private(set) var scope: UserDataScope
    private var store: KeyValueStore { location.store(for: scope) }
    private var defaultsKey: String { scope.key(UserDataVault.favoritesKey) }

    /// The app's store: the signed-in account's copy (or the guest places), following sign-in and
    /// sign-out.
    convenience init() {
        self.init(location: .live, scope: .current, followsAccount: true)
    }

    /// One fixed backing store, guest scope (tests).
    convenience init(store: KeyValueStore) {
        self.init(location: UserDataLocation(guest: store, accounts: store), scope: .guest, followsAccount: false)
    }

    init(location: UserDataLocation, scope: UserDataScope, followsAccount: Bool) {
        self.location = location
        self.scope = scope
        load()
        // Another store on the same storage saved (the phone's list while the car's is open,
        // or a sync applied on the phone): read it again. iCloud's notice covers only other
        // devices, and account copies aren't on iCloud at all.
        NotificationCenter.default.addObserver(self, selector: #selector(localChange(_:)),
                                               name: Self.didChangeLocally, object: nil)
        if followsAccount {
            NotificationCenter.default.addObserver(self, selector: #selector(scopeChanged(_:)),
                                                   name: UserDataScope.didChange, object: nil)
        }
        if let ubiquitousStore = location.guest as? NSUbiquitousKeyValueStore {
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

    @objc private func scopeChanged(_ note: Notification) {
        guard let next = note.object as? UserDataScope else { return }
        switchScope(to: next)
    }

    /// Opens another account's copy (or the guest places). Nothing is carried across.
    func switchScope(to next: UserDataScope) {
        guard next != scope else { return }
        scope = next
        load()
    }

    @objc private func externalChange() {
        // iCloud only carries the guest places.
        guard scope == .guest else { return }
        load()
    }

    static let didChangeLocally = Notification.Name("FavoritesStore.didChangeLocally")

    @objc private func localChange(_ note: Notification) {
        guard let other = note.object as? FavoritesStore, other !== self,
              (other.store as AnyObject) === (store as AnyObject), other.defaultsKey == defaultsKey else { return }
        load()
    }

    func isFavorite(_ result: SearchResult) -> Bool {
        favorite(matching: result) != nil
    }

    /// The saved favorite `result` is, if any: the best candidate by `PlaceIdentity.starMatch`
    /// (measured from the result's position). The same title and subtitle within 100 m, the
    /// nearest of those; another name only for a renamed address, never for a business. So
    /// "Chase Bank" at the very spot of a saved "Smile Dental" shows unsaved, and saving it keeps
    /// the dentist.
    func favorite(matching result: SearchResult) -> FavoritePlace? {
        let target = Self.identity(of: result)
        return favorites
            .compactMap { favorite in favorite.identity.starMatch(for: target).map { (favorite, $0) } }
            .min { $0.1 < $1.1 }?.0
    }

    /// Whether `favorite` could be `result` saved (`PlaceIdentity.starMatch`).
    static func matches(_ favorite: FavoritePlace, _ result: SearchResult) -> Bool {
        favorite.identity.starMatch(for: identity(of: result)) != nil
    }

    /// A search result as a saved place: what it would be saved as.
    static func identity(of result: SearchResult) -> PlaceIdentity {
        PlaceIdentity(
            title: result.title, subtitle: result.subtitle, isAddress: result.isAddress,
            address: result.isAddress ? result.addressLine : nil,
            latitude: result.coordinate.latitude, longitude: result.coordinate.longitude)
    }

    /// Unsaves the favorite `result` matches (only that one, by its id), or saves `result`.
    func toggle(_ result: SearchResult) {
        if let match = favorite(matching: result) {
            favorites.removeAll { $0.id == match.id }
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

    /// Adds guest favorites to this (account) list, when the person chose to import them.
    /// A place already saved here keeps this list's version, and a Home or Work this list
    /// already has wins over the imported one's. `skippingNearby` as in `merging`.
    func importFavorites(_ incoming: [FavoritePlace], skippingNearby: Bool = true) {
        let merged = Self.merging(favorites, with: incoming, skippingNearby: skippingNearby)
        guard merged != favorites else { return }
        favorites = merged
        save()
    }

    /// An incoming favorite is skipped only when this list already holds it (its id) or the same
    /// place: two "100 Main St" in different towns are both kept. `skippingNearby` (a guest
    /// import, whose skipped copy stays on the guest list) also skips a renamed result at one spot
    /// (`FavoritePlace.isSamePlace`); without it (the quarantined list from an earlier version,
    /// deleted after the import) only the same name is skipped (`isSameNamedPlace`), so nothing
    /// under another name is lost. Roles as in `SyncSnapshot.collapsingFavorites`, and never lost
    /// or handed to another place: a Home or Work nothing here holds moves from a skipped copy to
    /// the copy here only when that one is the same id or the same name (`isSameNamedPlace`) and
    /// has no role. A copy holding a role that would otherwise be lost is added instead: one under
    /// another name at the spot (a dentist's Home never goes to the bank downstairs), one of the
    /// same place holding another role than the one here, and one with this list's id holding
    /// another role (added under a new id, so one id never names two entries). A role this list
    /// already holds stays where it is.
    static func merging(_ existing: [FavoritePlace], with incoming: [FavoritePlace],
                        skippingNearby: Bool = true) -> [FavoritePlace] {
        var result = existing
        for var item in incoming {
            if let role = item.role, result.contains(where: { $0.role == role }) { item.role = nil }
            // From here a role `item` still holds is one nothing in `result` holds.
            let role = item.role
            let takesRole = { (kept: FavoritePlace) in kept.role == nil || role == nil }
            if let byID = result.firstIndex(where: { $0.id == item.id }) {
                if takesRole(result[byID]) {
                    if let role { result[byID].role = role }
                } else {
                    result.append(item.withNewID())
                }
                continue
            }
            let sameName = result.firstIndex(where: { $0.isSameNamedPlace(as: item) && takesRole($0) })
            // A nearby copy under another name is skipped only with no role to carry.
            let nearby = skippingNearby && role == nil ? result.firstIndex(where: { $0.isSamePlace(as: item) }) : nil
            guard let match = sameName ?? nearby else {
                result.append(item)
                continue
            }
            if let role { result[match].role = role }
        }
        return result
    }

    private func load() {
        favorites = store.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode([FavoritePlace].self, from: $0) } ?? []
        // Spotlight follows whoever's list is open: signing out takes an account's places out
        // of system search with it.
        SpotlightIndexer.index(favorites)
        // Nothing saved (or signed out of iCloud): no Home for the widget to offer.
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
        NotificationCenter.default.post(name: Self.didChangeLocally, object: self)
    }

    /// The widget (on the phone and in CarPlay) offers "Drive Home" when there's no trip, so it
    /// needs to know whether a Home is saved; it lives in its own process.
    private func publishHomeForWidget() {
        NavigationWidgetDataStore.setHomeSaved(favorite(with: .home) != nil)
    }
}
