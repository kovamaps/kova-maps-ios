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
    /// (the loose rule, measured from the result's position). Under the same title, a business
    /// matches with equal subtitles within 100 m, with either subtitle empty (a map tap's) within
    /// 30 m, or with subtitles written differently (the web's and iOS's) within 10 m; an address
    /// matches within 100 m when the full addresses don't disagree. Another name matches only for
    /// two addresses within 10 m (the geocoder renaming one building), never for a business. The
    /// same name ranks before another name, then a candidate with a position before one without,
    /// then the nearest. So "Chase Bank" at the very spot of a saved "Smile Dental" shows
    /// unsaved, and saving it keeps the dentist.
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
            latitude: result.coordinate.latitude, longitude: result.coordinate.longitude,
            isBikeStation: result.isBikeStation)
    }

    /// Whether unsaving `favorite` from a star must be confirmed first: it holds Home or Work, or a
    /// name the person gave it, which the unsave would lose. A plain favorite unsaves at once.
    static func unsavingNeedsConfirmation(_ favorite: FavoritePlace) -> Bool {
        favorite.role != nil || !(favorite.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    /// A tap on `result`'s star: saves it, or unsaves a plain favorite at once. When the favorite
    /// it matches holds Home or Work or a custom name (`unsavingNeedsConfirmation`), nothing
    /// changes and that favorite is returned for the caller to confirm; `remove(_:)` then unsaves
    /// exactly that one, by its id.
    @discardableResult
    func toggleUnlessConfirming(_ result: SearchResult) -> FavoritePlace? {
        if let match = favorite(matching: result), Self.unsavingNeedsConfirmation(match) { return match }
        toggle(result)
        return nil
    }

    /// Unsaves the favorite `result` matches (only that one, by its id), or saves `result`. With
    /// no confirmation: a star uses `toggleUnlessConfirming`.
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
                    address: result.isAddress ? result.addressLine : nil,
                    isBikeStation: result.isBikeStation ? true : nil,
                    isFacility: result.isFacility ? true : nil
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
    /// Returns which favorite here each guest copy skipped at one spot was matched to
    /// (`mergingRecordingSpots`), so what comes after the import resolves it to the same one.
    @discardableResult
    func importFavorites(_ incoming: [FavoritePlace], skippingNearby: Bool = true) -> FavoritePlace.SpotMatches {
        let (merged, spots) = Self.mergingRecordingSpots(favorites, with: incoming, skippingNearby: skippingNearby)
        guard merged != favorites else { return spots }
        favorites = merged
        save()
        return spots
    }

    /// Gives this list's copy of each of `guest` (the same place by the strict rule) that guest
    /// copy's custom name, emoji and colour (`takingDetails(_:from:)`), when the person chose the
    /// version saved while signed out over the account's. `spots`: the matches the import
    /// recorded (`importFavorites`).
    func takeDetails(from guest: [FavoritePlace], spots: FavoritePlace.SpotMatches = [:]) {
        let updated = Self.takingDetails(favorites, from: guest, spots: spots)
        guard updated != favorites else { return }
        favorites = updated
        save()
    }

    /// `existing` with the first copy of each `guest` favorite's place (`isSameNamedPlace`)
    /// taking that guest copy's custom details (`FavoritePlace.takingDetails`), unless a copy
    /// here already holds them all (`holdsDetails`). With no such copy, the one address here the
    /// guest copy is at the spot of (`FavoritePlace.sameSpotMatchIndex`, which the import skipped)
    /// takes them, the guest copy's shown name and a full address it lacks
    /// (`FavoritePlace.takingDetailsAtSameSpot`), unless it already holds them (`holdsAtSameSpot`).
    /// An ambiguous guest copy (more than one address here could be meant) changes nothing. The
    /// match is resolved against `existing`, so the guest list's order never picks another one,
    /// and a match the import recorded (`spots`, `FavoritePlace.sameSpotMatchIndex(in:recorded:)`)
    /// is the one it picks.
    /// Two guest copies at one spot under two shown names can't both be the one address here:
    /// the first in guest order renames it, and each later one is added as its own favorite
    /// (without a role this list already holds), so neither stays on the guest list to be offered
    /// again and nothing is lost. Otherwise nothing is added or removed, and roles stay.
    static func takingDetails(_ existing: [FavoritePlace], from guest: [FavoritePlace],
                              spots: FavoritePlace.SpotMatches = [:]) -> [FavoritePlace] {
        var result = existing
        var renamedAtSpot = Set<Int>()
        for item in guest {
            if let index = result.firstIndex(where: { $0.isSameNamedPlace(as: item) }) {
                guard !result.contains(where: { $0.isSameNamedPlace(as: item) && $0.holdsDetails(of: item) }) else { continue }
                result[index] = result[index].takingDetails(from: item)
            } else if let index = item.sameSpotMatchIndex(in: existing, recorded: spots) {
                if renamedAtSpot.contains(index), result[index].displayTitle != item.displayTitle {
                    guard !result.contains(where: { $0.isExactlyWithSameDetails(item) }) else { continue }
                    var added = result.contains(where: { $0.id == item.id }) ? item.withNewID() : item
                    if let role = added.role, result.contains(where: { $0.role == role }) { added.role = nil }
                    result.append(added)
                    continue
                }
                guard !result[index].holdsAtSameSpot(item) else { continue }
                result[index] = result[index].takingDetailsAtSameSpot(from: item)
                renamedAtSpot.insert(index)
            }
        }
        return result
    }

    /// An incoming favorite is skipped only when this list already holds it (its id) or the same
    /// place by the strict rule (`isSameNamedPlace`: the same title and subtitle, so a legacy
    /// "Starbucks" with no subtitle is never taken for a branch with one): two "100 Main St" in
    /// different towns are both kept. The strict rule is applied to both lists as one
    /// (`PlaceIdentity.places`), so a copy is skipped for another only when every copy of that
    /// place, here or incoming, matches every other: the order of either list never changes what
    /// is kept, and a chain of copies reaching past 100 m is added whole, not cut at one end.
    /// A copy skipped by id or by the strict rule gives the copy here any custom name, emoji or
    /// colour it lacks (`FavoritePlace.fillingDetails`, as the sync collapse does; this list's own
    /// values win), so a guest import can take that guest copy off the guest list
    /// (`SyncCoordinator.kept`) without losing its details, and the legacy list can be deleted. A
    /// guest copy whose own name, emoji or colour differs from this list's stays on the guest list.
    /// `skippingNearby` (a guest import) also skips an address this list holds renamed at one spot
    /// (`FavoritePlace.sameSpotMatchIndex`: the one address here it can be; an ambiguous one is
    /// added), never a business under another name: the bank under a saved dentist is added. That
    /// copy's name, emoji and colour are never given to another name here, nor its full address:
    /// only a copy here shown under the same name takes a full address it lacks
    /// (`FavoritePlace.fillingAddress`), since under another name it may be the house next door
    /// ("102 Main St" seven metres from "100 Main St") and nothing here may change before the
    /// person chooses. It stays on the guest list, and is offered as a choice
    /// (`SyncCoordinator.conflicting`), whose "Use This Phone's Version" gives it the address.
    /// Without it (the quarantined list from an earlier version, deleted after the
    /// import) nothing under another name or subtitle is skipped. Roles as in
    /// `SyncSnapshot.collapsingFavorites`, and never lost or handed to another place: a Home or
    /// Work nothing here holds moves from a skipped copy to the copy here only when that one is
    /// the same id or the same place by the strict rule and has no role. A copy holding a role
    /// that would otherwise be lost is added instead: one under another name at the spot (a
    /// dentist's Home never goes to the bank downstairs), one of the same place holding another
    /// role than the one here, and one with this list's id holding another role (added under a new
    /// id, so one id never names two entries). A role this list already holds stays where it is.
    static func merging(_ existing: [FavoritePlace], with incoming: [FavoritePlace],
                        skippingNearby: Bool = true) -> [FavoritePlace] {
        mergingRecordingSpots(existing, with: incoming, skippingNearby: skippingNearby).favorites
    }

    /// `merging`, also returning which entry here (its id) each incoming copy skipped at one spot
    /// was matched to: resolved against `existing`, before this import added anything, so the
    /// copies it adds (a guest's Home at the same door) never make the match ambiguous afterwards
    /// (`SyncCoordinator.kept`, `conflicting`, and "Use This Phone's Version").
    static func mergingRecordingSpots(_ existing: [FavoritePlace], with incoming: [FavoritePlace],
                                      skippingNearby: Bool = true)
        -> (favorites: [FavoritePlace], spots: FavoritePlace.SpotMatches) {
        var spots: FavoritePlace.SpotMatches = [:]
        // Which place each entry of both lists is: `existing` first, then `incoming`.
        var placeOf = [Int](repeating: 0, count: existing.count + incoming.count)
        let places = PlaceIdentity.places(in: existing + incoming, id: \.id, isSame: { $0.isSameNamedPlace(as: $1) })
        for (place, members) in places.enumerated() {
            for index in members { placeOf[index] = place }
        }
        var result = existing
        var resultPlace = Array(placeOf.prefix(existing.count))
        for (offset, var item) in incoming.enumerated() {
            let place = placeOf[existing.count + offset]
            if let role = item.role, result.contains(where: { $0.role == role }) { item.role = nil }
            // From here a role `item` still holds is one nothing in `result` holds.
            let role = item.role
            let takesRole = { (kept: FavoritePlace) in kept.role == nil || role == nil }
            // A skipped copy's details go to the kept one: the legacy list is deleted after its
            // import, and a guest copy the strict rule skipped comes off the guest list.
            let fill = { (kept: FavoritePlace) in kept.fillingDetails(from: item) }
            if let byID = result.firstIndex(where: { $0.id == item.id }) {
                if takesRole(result[byID]) {
                    if let role { result[byID].role = role }
                    result[byID] = fill(result[byID])
                } else {
                    result.append(item.withNewID())
                    resultPlace.append(place)
                }
                continue
            }
            if let sameName = result.indices.first(where: { resultPlace[$0] == place && takesRole(result[$0]) }) {
                if let role { result[sameName].role = role }
                result[sameName] = fill(result[sameName])
                continue
            }
            // An address renamed at one spot is skipped only by a guest import, with no role to
            // carry, and only for the one entry here it can be (`sameSpotMatchIndex`: an
            // ambiguous copy is added as its own, by the strict rule). Its name, emoji and colour
            // stay on its guest copy, never given to another name, and so does its full
            // address: only an entry here shown under the same name, with the same underlying
            // title, takes one it lacks (`fillingAddress`), so taking that guest copy off loses
            // nothing. Otherwise (a shared custom name over two streets, say) it may be the next
            // house, and the entry here changes only by the person's choice.
            // Only this list's own entries pick the match, recorded for what follows the import.
            // A second guest copy whose full address no longer agrees with one filled is another
            // building: it is added.
            if skippingNearby, role == nil, let spot = item.sameSpotMatchIndex(in: existing),
               result[spot].isSameAddressSpot(as: item) {
                if result[spot].displayTitle == item.displayTitle, result[spot].title == item.title {
                    result[spot] = result[spot].fillingAddress(from: item)
                }
                spots[item.id] = result[spot].id
                continue
            }
            result.append(item)
            resultPlace.append(place)
        }
        return (result, spots)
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
