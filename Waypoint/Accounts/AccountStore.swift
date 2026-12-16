import Foundation
import Observation

/// The signed-in account, persisted across launches.
///
/// Local-only on purpose, and stored in `UserDefaults` rather than the iCloud key-value store the
/// favorites use: an account is a property of *this install*, not something to broadcast to the
/// user's other devices. Signing in on the iPhone shouldn't silently sign in the iPad.
///
/// There is no token here. When a backend exists, its session token goes in the Keychain — see
/// `SyncBackend`.
@Observable
@MainActor
final class AccountStore {
    static let shared = AccountStore()

    private(set) var account: Account?

    var isSignedIn: Bool { account != nil }

    private let store: KeyValueStore
    nonisolated static let storageKey = "waypoint.account"

    private struct SavedAccount: Codable {
        var account: Account?
        var cacheEpoch: UUID
        var purgePending: Bool
        // Older installations lack this field. An account change revokes import
        // of any unscoped road cache left over from before the upgrade.
        var mayImportRoadCache: Bool?
    }

    private var mayImportRoadCache = false

    nonisolated static func roadCacheImportEpoch(in store: KeyValueStore = UserDefaults.standard) -> UUID? {
        guard let saved = savedAccount(in: store), !saved.purgePending, saved.mayImportRoadCache != false else { return nil }
        return saved.cacheEpoch
    }

    private var cacheEpoch = UUID()
    private(set) var purgePending = false

    private nonisolated static func savedAccount(in store: KeyValueStore) -> SavedAccount? {
        store.data(forKey: storageKey).flatMap { try? JSONDecoder().decode(SavedAccount.self, from: $0) }
    }

    nonisolated static func persistedCacheEpoch(in store: KeyValueStore = UserDefaults.standard) -> UUID? {
        savedAccount(in: store)?.cacheEpoch
    }

    /// The account saved by `AccountStore`, read without one (any thread): the local stores ask
    /// it which account's copy to open.
    nonisolated static func persistedAccount(in store: KeyValueStore) -> Account? {
        if let saved = savedAccount(in: store) { return saved.account }
        return store.data(forKey: storageKey).flatMap { try? JSONDecoder().decode(Account.self, from: $0) }
    }

    init(store: KeyValueStore = UserDefaults.standard) {
        self.store = store
        load()
    }

    /// Saves the account and switches the local stores to its copy of favorites and recents
    /// (`UserDataScope.didChange`).
    func signIn(_ account: Account) {
        let changed = self.account?.id != account.id
        self.account = account
        saveAccountChange(changed)
        if changed { announceScope() }
    }

    /// Clears the local identity and switches the stores back to the guest places. Clearing the
    /// account's own copy from this device is `SyncCoordinator`'s job (`UserDataVault`).
    func signOut() {
        let changed = account != nil
        account = nil
        saveAccountChange(changed)
        if changed { announceScope() }
    }

    private func announceScope() {
        let scope = UserDataScope.scope(for: account)
        // The app's own account first tells the widget whose entries it may show, before the
        // stores switch and publish the new person's Home.
        if self === Self.shared { NavigationWidgetDataStore.setOwner(scope.widgetOwner, newSession: true) }
        NotificationCenter.default.post(name: UserDataScope.didChange, object: scope)
    }

    private func load() {
        if let saved = Self.savedAccount(in: store) {
            account = saved.account
            mayImportRoadCache = !saved.purgePending && saved.mayImportRoadCache != false
            cacheEpoch = saved.cacheEpoch
            purgePending = saved.purgePending
        } else {
            account = Self.persistedAccount(in: store)
            purgePending = true
            save()
        }
    }

    private func saveAccountChange(_ changed: Bool) {
        if changed {
            mayImportRoadCache = false
            cacheEpoch = UUID()
            purgePending = true
            AccountSession.advance { save() }
        } else {
            save()
        }
    }

    /// The epoch prevents a delayed purge from acknowledging a later account switch.
    func purgePlaceCaches(using purge: () async -> Bool) async {
        guard purgePending else { return }
        let epoch = cacheEpoch
        guard await purge(), cacheEpoch == epoch else { return }
        purgePending = false
        save()
    }

    private func save() {
        // Persist the account, cache epoch and pending purge as one value.
        let saved = SavedAccount(account: account, cacheEpoch: cacheEpoch, purgePending: purgePending,
                                 mayImportRoadCache: mayImportRoadCache)
        store.set(try? JSONEncoder().encode(saved), forKey: Self.storageKey)
    }
}
