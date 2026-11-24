import Foundation
import Observation

/// See `FavoritesStore`'s doc comment for why `NSUbiquitousKeyValueStore` and not `UserDefaults`,
/// and its last-write-wins-per-key sync caveat — same tradeoff applies here.
@Observable
final class RecentSearchesStore {
    private(set) var recents: [RecentSearch] = []

    /// See `FavoritesStore.onChange` — same contract, same reason.
    var onChange: (() -> Void)?

    private let defaultsKey = "com.danielguzman.waypoint.recentSearches"
    static let maxCount = 10
    private var maxCount: Int { Self.maxCount }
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

    private func load() {
        defer { recents.removeAll { $0.title == "Unknown Location" || $0.title == "Dropped Pin" } }
        guard let data = store.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([RecentSearch].self, from: data) else { return }
        recents = decoded
    }

    private func save() {
        writeToStore()
        onChange?()
    }

    private func writeToStore() {
        guard let data = try? JSONEncoder().encode(recents) else { return }
        store.set(data, forKey: defaultsKey)
        (store as? NSUbiquitousKeyValueStore)?.synchronize()
    }
}
