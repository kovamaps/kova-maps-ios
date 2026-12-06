import CryptoKit
import Foundation

/// Whose favorites and recents the local stores hold.
///
/// - **Guest** (signed out): iCloud's key-value store, so a signed-out person's places still
///   follow them between their own Apple devices. Under `.guest` keys, not the original ones:
///   those held whoever was signed in, and are left alone as the migration's source (an older
///   build on another device may still use them).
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
        case .guest: "\(base).guest"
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

    /// Before per-account data, favorites and recents sat under the original keys whoever was
    /// signed in. Someone signed in when this build first runs keeps them in that account's
    /// copy; someone signed out keeps them as guest places. The original keys are only read,
    /// never removed: they're shared through iCloud with this person's other devices, which may
    /// not have migrated yet (or run an older build). Runs once per device; safe to call often.
    static func migrateIfNeeded(location: UserDataLocation = .live, flags: UserDefaults = .standard) {
        migrationLock.lock()
        defer { migrationLock.unlock() }
        guard !flags.bool(forKey: migrationFlag) else { return }
        if let account = AccountStore.persistedAccount(in: flags) {
            migrate(account: account, location: location, flags: flags)
        } else {
            copyLegacy(into: .guest, location: location)
        }
        flags.set(true, forKey: migrationFlag)
    }

    static func migrate(account: Account, location: UserDataLocation, flags: UserDefaults) {
        copyLegacy(into: .account(account.id), location: location)
        // The first sync after this is a plain union: with no base, nothing that differs between
        // this copy and the server can be taken for a deletion and removed from the server.
        flags.removeObject(forKey: syncBaseKey(for: account.id))
    }

    /// Copies the original keys into `scope`'s keys wherever that scope has nothing yet.
    private static func copyLegacy(into scope: UserDataScope, location: UserDataLocation) {
        let target = location.store(for: scope)
        for base in dataKeys {
            if target.data(forKey: scope.key(base)) == nil, let legacy = location.guest.data(forKey: base) {
                target.set(legacy, forKey: scope.key(base))
            }
        }
        (target as? NSUbiquitousKeyValueStore)?.synchronize()
    }

    /// The guest places on this device, for the import offer.
    static func guestSnapshot(location: UserDataLocation = .live) -> SyncSnapshot {
        SyncSnapshot(favorites: guestFavorites(location), recents: guestRecents(location), updatedAt: Date())
    }

    /// Takes `imported` off the guest places, after they were added to an account. Only those
    /// entries: a guest place added since the offer was made (on another device) stays.
    static func removeFromGuest(_ imported: SyncSnapshot, location: UserDataLocation = .live) {
        let favoriteIDs = Set(imported.favorites.map(\.id))
        let recentIDs = Set(imported.recents.map(\.id))
        let encoder = JSONEncoder()
        let favorites = guestFavorites(location).filter { !favoriteIDs.contains($0.id) }
        let recents = guestRecents(location).filter { !recentIDs.contains($0.id) }
        write(favorites.isEmpty ? nil : try? encoder.encode(favorites), UserDataScope.guest.key(favoritesKey), location.guest)
        write(recents.isEmpty ? nil : try? encoder.encode(recents), UserDataScope.guest.key(recentsKey), location.guest)
        (location.guest as? NSUbiquitousKeyValueStore)?.synchronize()
    }

    private static func write(_ data: Data?, _ key: String, _ store: KeyValueStore) {
        if let data { store.set(data, forKey: key) } else { store.removeObject(forKey: key) }
    }

    private static func guestFavorites(_ location: UserDataLocation) -> [FavoritePlace] {
        location.guest.data(forKey: UserDataScope.guest.key(favoritesKey))
            .flatMap { try? JSONDecoder().decode([FavoritePlace].self, from: $0) } ?? []
    }

    private static func guestRecents(_ location: UserDataLocation) -> [RecentSearch] {
        location.guest.data(forKey: UserDataScope.guest.key(recentsKey))
            .flatMap { try? JSONDecoder().decode([RecentSearch].self, from: $0) } ?? []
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
