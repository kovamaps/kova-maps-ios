import CryptoKit
import Foundation

/// Whose favorites and recents the local stores hold.
///
/// - **Guest** (signed out): the original keys in iCloud's key-value store, so a signed-out
///   person's places still follow them between their own Apple devices.
/// - **Account**: a separate copy per account, in this device's `UserDefaults`, under keys
///   suffixed with the account. The server sync (`SyncCoordinator`) carries it between devices.
///   It stays off iCloud on purpose: iCloud is tied to the Apple ID, not to the Kova account, so
///   a second person signing in on a shared iPad would otherwise read the first person's places,
///   and clearing a copy on sign-out would wipe it from every device on that Apple ID.
///
/// Nothing moves between the two on its own. Signing in offers to import the guest places
/// (`SyncCoordinator.pendingGuestImport`); signing out or deleting the account clears that
/// account's copy from this device (`UserDataVault.clearAccount`).
enum UserDataScope: Equatable, Sendable {
    case guest
    case account(String)

    /// Posted on the main thread after the signed-in account changes; the object is the new
    /// `UserDataScope`. Long-lived stores (the phone's, the car's) reload from it.
    static let didChange = Notification.Name("UserDataScope.didChange")

    /// From the persisted account (`AccountStore`), after the one-time migration has run.
    static var current: UserDataScope {
        UserDataVault.migrateIfNeeded()
        return scope(for: AccountStore.persistedAccount(in: UserDefaults.standard))
    }

    static func scope(for account: Account?) -> UserDataScope {
        account.map { .account($0.id) } ?? .guest
    }

    /// The storage key for `base` in this scope.
    func key(_ base: String) -> String {
        switch self {
        case .guest: base
        case .account(let id): "\(base).account.\(Self.keyComponent(id))"
        }
    }

    /// Account ids are UUIDs (Supabase) or provider ids (a local-only sign-in). Anything that
    /// isn't plain is hashed, so an id can never collide with or reach into another key.
    static func keyComponent(_ id: String) -> String {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        if !id.isEmpty, id.count <= 128, id.unicodeScalars.allSatisfy(plain.contains) { return id.lowercased() }
        return "h" + SHA256.hash(data: Data(id.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

/// Where each scope's data lives.
struct UserDataLocation {
    /// Guest data (iCloud key-value store in the app).
    let guest: KeyValueStore
    /// Account copies (this device only).
    let accounts: KeyValueStore

    static var live: UserDataLocation {
        UserDataLocation(guest: NSUbiquitousKeyValueStore.default, accounts: UserDefaults.standard)
    }

    func store(for scope: UserDataScope) -> KeyValueStore {
        scope == .guest ? guest : accounts
    }
}

/// Lifecycle of the per-account copies: the one-time migration, guest import and clearing.
enum UserDataVault {
    static let favoritesKey = "com.danielguzman.waypoint.favorites"
    static let recentsKey = "com.danielguzman.waypoint.recentSearches"
    static let dataKeys = [favoritesKey, recentsKey]
    static let migrationFlag = "com.danielguzman.waypoint.userData.perAccount.v1"

    static func syncBaseKey(for accountID: String) -> String {
        "com.danielguzman.waypoint.syncBase.\(accountID)"
    }

    private static let migrationLock = NSLock()

    /// Before per-account data, favorites and recents sat under the guest keys whoever was
    /// signed in. Someone signed in when this build first runs keeps them: they move to that
    /// account's copy, and the guest keys are emptied so they don't show signed out. Someone
    /// signed out keeps them as guest data. Runs once per device; safe to call often.
    static func migrateIfNeeded(location: UserDataLocation = .live, flags: UserDefaults = .standard) {
        migrationLock.lock()
        defer { migrationLock.unlock() }
        guard !flags.bool(forKey: migrationFlag) else { return }
        if let account = AccountStore.persistedAccount(in: flags) {
            migrate(account: account, location: location, flags: flags)
        }
        flags.set(true, forKey: migrationFlag)
    }

    static func migrate(account: Account, location: UserDataLocation, flags: UserDefaults) {
        let scope = UserDataScope.account(account.id)
        for base in dataKeys {
            if location.accounts.data(forKey: scope.key(base)) == nil, let legacy = location.guest.data(forKey: base) {
                location.accounts.set(legacy, forKey: scope.key(base))
            }
            location.guest.removeObject(forKey: base)
        }
        // The first sync after this is a plain union: with no base, nothing that differs between
        // this copy and the server can be taken for a deletion and removed from the server.
        flags.removeObject(forKey: syncBaseKey(for: account.id))
        (location.guest as? NSUbiquitousKeyValueStore)?.synchronize()
    }

    /// The guest places on this device, for the import offer.
    static func guestSnapshot(location: UserDataLocation = .live) -> SyncSnapshot {
        let decoder = JSONDecoder()
        let favorites = location.guest.data(forKey: favoritesKey).flatMap { try? decoder.decode([FavoritePlace].self, from: $0) } ?? []
        let recents = location.guest.data(forKey: recentsKey).flatMap { try? decoder.decode([RecentSearch].self, from: $0) } ?? []
        return SyncSnapshot(favorites: favorites, recents: recents, updatedAt: Date())
    }

    /// Empties the guest places (after they were imported into an account).
    static func clearGuest(location: UserDataLocation = .live) {
        for base in dataKeys { location.guest.removeObject(forKey: base) }
        (location.guest as? NSUbiquitousKeyValueStore)?.synchronize()
    }

    /// Removes an account's copy from this device: its favorites and recents and its sync base.
    /// (The coordinator also clears the widget's App Group keys.) The server copy is untouched;
    /// signing in again pulls it back.
    static func clearAccount(_ accountID: String, location: UserDataLocation = .live, flags: UserDefaults = .standard) {
        let scope = UserDataScope.account(accountID)
        for base in dataKeys { location.accounts.removeObject(forKey: scope.key(base)) }
        flags.removeObject(forKey: syncBaseKey(for: accountID))
    }
}
