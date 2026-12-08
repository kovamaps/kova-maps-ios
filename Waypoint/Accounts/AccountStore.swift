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
    private let key = AccountStore.storageKey
    nonisolated static let storageKey = "waypoint.account"

    /// The account saved by `AccountStore`, read without one (any thread): the local stores ask
    /// it which account's copy to open.
    nonisolated static func persistedAccount(in store: KeyValueStore) -> Account? {
        store.data(forKey: storageKey).flatMap { try? JSONDecoder().decode(Account.self, from: $0) }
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
        save()
        if changed { announceScope() }
    }

    /// Clears the local identity and switches the stores back to the guest places. Clearing the
    /// account's own copy from this device is `SyncCoordinator`'s job (`UserDataVault`).
    func signOut() {
        let changed = account != nil
        account = nil
        save()
        if changed { announceScope() }
    }

    private func announceScope() {
        let scope = UserDataScope.scope(for: account)
        // Anything still running for the outgoing account drops its result from here on.
        AccountSession.advance()
        // The app's own account first tells the widget whose entries it may show, before the
        // stores switch and publish the new person's Home.
        if self === Self.shared { NavigationWidgetDataStore.setOwner(scope.widgetOwner, newSession: true) }
        NotificationCenter.default.post(name: UserDataScope.didChange, object: scope)
    }

    private func load() {
        account = Self.persistedAccount(in: store)
    }

    private func save() {
        guard let account else {
            store.set(nil, forKey: key)
            return
        }
        store.set(try? JSONEncoder().encode(account), forKey: key)
    }
}
