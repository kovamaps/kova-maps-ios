import Foundation
import Observation

/// See `FavoritesStore`'s doc comment: guest recents ride iCloud's key-value store, an account's
/// recents are its own copy on this device (see `UserDataScope`).
@Observable
final class RecentSearchesStore {
    private(set) var recents: [RecentSearch] = []

    /// See `FavoritesStore.onChange` — same contract, same reason.
    var onChange: (() -> Void)?

    static let maxCount = 10
    private var maxCount: Int { Self.maxCount }
    private let location: UserDataLocation
    private(set) var scope: UserDataScope
    private var store: KeyValueStore { location.store(for: scope) }
    private var defaultsKey: String { scope.key(UserDataVault.recentsKey) }

    /// The app's store, following sign-in and sign-out.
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
        // Another store on the same storage (the phone's search, while the car's list is
        // open) saved: read it again. iCloud's notice covers only other devices, so a place
        // searched on the phone never reached the car's Recents until the car reconnected.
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

    @objc private func externalChange() {
        // iCloud only carries the guest recents.
        guard scope == .guest else { return }
        load()
    }

    @objc private func scopeChanged(_ note: Notification) {
        guard let next = note.object as? UserDataScope else { return }
        switchScope(to: next)
    }

    /// Opens another account's recents (or the guest ones). Nothing is carried across.
    func switchScope(to next: UserDataScope) {
        guard next != scope else { return }
        scope = next
        load()
    }

    static let didChangeLocally = Notification.Name("RecentSearchesStore.didChangeLocally")

    @objc private func localChange(_ note: Notification) {
        guard let other = note.object as? RecentSearchesStore, other !== self,
              (other.store as AnyObject) === (store as AnyObject), other.defaultsKey == defaultsKey else { return }
        load()
    }

    func add(_ result: SearchResult) {
        guard result.title != "Unknown Location", result.title != "Dropped Pin" else { return }
        let entry = RecentSearch(
            id: UUID(),
            title: result.title,
            subtitle: result.subtitle,
            latitude: result.coordinate.latitude,
            longitude: result.coordinate.longitude,
            date: Date()
        )
        recents.removeAll { $0.title == entry.title && $0.subtitle == entry.subtitle }
        recents.insert(entry, at: 0)
        if recents.count > maxCount {
            recents.removeLast(recents.count - maxCount)
        }
        save()
    }

    func remove(_ recent: RecentSearch) {
        recents.removeAll { $0.id == recent.id }
        save()
    }

    func clear() {
        recents.removeAll()
        save()
    }

    /// See `FavoritesStore.applySynced` — same contract, same reason.
    func applySynced(_ synced: [RecentSearch]) {
        recents = synced
        writeToStore()
    }

    /// Adds guest recents to this (account) list, when the person chose to import them: newest
    /// first, one per place, the usual ten. `skippingNearby` as in `merging`.
    func importRecents(_ incoming: [RecentSearch], skippingNearby: Bool = true) {
        let merged = Self.merging(recents, with: incoming, skippingNearby: skippingNearby)
        guard merged != recents else { return }
        recents = merged
        save()
    }

    /// Newest first, one per id or place by the strict rule (`RecentSearch.isSameNamedPlace`: two
    /// "100 Main St" in different towns are two places, and a recent with no subtitle never joins
    /// two branches that each have one), at most `maxCount`. `skippingNearby` (a
    /// guest import, whose skipped copy stays on the guest list) also skips an incoming result
    /// this list holds renamed at one spot (`isSamePlace`). This list's own recents are never
    /// dropped for another name.
    static func merging(_ existing: [RecentSearch], with incoming: [RecentSearch],
                        skippingNearby: Bool = true) -> [RecentSearch] {
        let fresh = !skippingNearby ? incoming : incoming.filter { item in
            !existing.contains { $0.id != item.id && !$0.isSameNamedPlace(as: item) && $0.isSamePlace(as: item) }
        }
        var result: [RecentSearch] = []
        for item in (existing + fresh).sorted(by: { $0.date > $1.date }) where result.count < maxCount {
            if result.contains(where: { $0.id == item.id || $0.isSameNamedPlace(as: item) }) { continue }
            result.append(item)
        }
        return result
    }

    private func load() {
        recents = store.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode([RecentSearch].self, from: $0) } ?? []
        recents.removeAll { $0.title == "Unknown Location" || $0.title == "Dropped Pin" }
    }

    private func save() {
        writeToStore()
        onChange?()
    }

    private func writeToStore() {
        guard let data = try? JSONEncoder().encode(recents) else { return }
        store.set(data, forKey: defaultsKey)
        (store as? NSUbiquitousKeyValueStore)?.synchronize()
        NotificationCenter.default.post(name: Self.didChangeLocally, object: self)
    }
}
