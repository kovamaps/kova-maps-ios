import CryptoKit
import Foundation
import os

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
/// account's copy from this device (`UserDataVault.clearAccount`). The list older builds kept
/// for everyone is quarantined at the upgrade and belongs to nobody until someone imports it
/// (`UserDataVault.migrateIfNeeded`).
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

    /// Who the widget's App Group entries belong to (`NavigationWidgetDataStore.setOwner`).
    var widgetOwner: String {
        switch self {
        case .guest: "guest"
        case .account(let id): "account.\(Self.keyComponent(id))"
        }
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

/// Counts account changes on this device (sign-in, sign-out, switching accounts) for as long as
/// the app runs. Work that was started for one account and finishes later (a Tower fetch, a
/// tap the car queued, a dashboard button) checks it still holds the number it started with,
/// and drops its result if not: the next person never gets the previous one's data.
enum AccountSession {
    private static let counter = OSAllocatedUnfairLock(initialState: 0)

    static var generation: Int { counter.withLock { $0 } }

    /// Called by `AccountStore` before it announces a new scope.
    @discardableResult
    static func advance(persist: () -> Void = {}) -> Int {
        counter.withLockUnchecked { state in
            persist()
            state &+= 1
            return state
        }
    }
}

/// Where each scope's data lives.
struct UserDataLocation {
    /// Guest data (iCloud key-value store in the app).
    let guest: KeyValueStore
    /// Account copies (this device only).
    let accounts: KeyValueStore

    static var live: UserDataLocation {
        #if DEBUG
        // UI tests: signed-out places stay on the device and start empty (`DebugFreshState`).
        if let sandbox = DebugFreshState.userDataStore {
            return UserDataLocation(guest: sandbox, accounts: UserDefaults.standard)
        }
        #endif
        return UserDataLocation(guest: NSUbiquitousKeyValueStore.default, accounts: UserDefaults.standard)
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
    /// Where the car was left (`ParkedCarStore`), per scope like the places, on this device only.
    static let parkedCarKey = "waypoint.parkedCar"
    static let pendingArrivalKey = "waypoint.pendingAirportArrival"

    static func syncBaseKey(for accountID: String) -> String {
        "com.danielguzman.waypoint.syncBase.\(accountID)"
    }

    private static let migrationLock = NSLock()

    /// Before per-account data, favorites and recents sat under the original keys whoever was
    /// signed in, and older builds kept them across sign-outs: whose they are isn't known. So
    /// the upgrade gives them to nobody. They're copied, untouched, into a quarantine on this
    /// device (`legacyQuarantineKey`, never iCloud), and nothing reads them from there except
    /// an import the person asks for (`importLegacy`), or a discard (`discardLegacy`). Until
    /// then they're not in Favorites, Recents, Spotlight, CarPlay or the widget, for a guest or
    /// for any account; an account's own places come back from the server.
    ///
    /// The import is offered only to the guest (whoever has the phone signed out) and to the
    /// account that was signed in when the upgrade ran (`legacyOwnerKey`), never to an account
    /// that signed in later, and the quarantine is deleted after `legacyLifetime`.
    ///
    /// The original keys are only read, never removed: they're shared through iCloud with this
    /// person's other devices, which may still run an older build. Runs once per device; safe to
    /// call often.
    static func migrateIfNeeded(location: UserDataLocation = .live, flags: UserDefaults = .standard) {
        migrationLock.lock()
        defer { migrationLock.unlock() }
        guard !flags.bool(forKey: migrationFlag) else { return }
        let legacy = SyncSnapshot(favorites: decode(location.guest.data(forKey: favoritesKey)),
                                  recents: decode(location.guest.data(forKey: recentsKey)),
                                  updatedAt: Date())
        let upgradeAccount = AccountStore.persistedAccount(in: flags)
        if !legacy.favorites.isEmpty || !legacy.recents.isEmpty, let data = try? JSONEncoder().encode(legacy) {
            flags.set(data, forKey: legacyQuarantineKey)
            flags.set(Date(), forKey: legacyQuarantinedAtKey)
            if let upgradeAccount {
                flags.set(upgradeAccount.id.lowercased(), forKey: legacyOwnerKey)
            } else {
                flags.removeObject(forKey: legacyOwnerKey)
            }
        }
        if let account = upgradeAccount {
            // The account's copy starts empty. With no base, the first sync is a plain union:
            // nothing on the server is taken for a deletion made on this device.
            flags.removeObject(forKey: syncBaseKey(for: account.id))
        }
        flags.set(true, forKey: migrationFlag)
    }

    /// The upgrade's quarantine of the old shared list (see `migrateIfNeeded`), on this device.
    static let legacyQuarantineKey = "userData.legacyQuarantine.v1"

    /// When the quarantine was made, and the account signed in then (absent: nobody was).
    static let legacyQuarantinedAtKey = "userData.legacyQuarantine.at"
    static let legacyOwnerKey = "userData.legacyQuarantine.owner"
    /// How long the quarantine waits for a decision before it's deleted.
    static let legacyLifetime: TimeInterval = 30 * 24 * 3600

    /// The quarantined list, if any is left, it hasn't expired, and `scope` may be offered it:
    /// the guest, or the account signed in at the upgrade. Reads only; `expireLegacy` deletes.
    static func legacySnapshot(for scope: UserDataScope, flags: UserDefaults = .standard, now: Date = Date()) -> SyncSnapshot? {
        guard let data = flags.data(forKey: legacyQuarantineKey) else { return nil }
        if let made = flags.object(forKey: legacyQuarantinedAtKey) as? Date, now.timeIntervalSince(made) >= legacyLifetime {
            return nil
        }
        guard mayImportLegacy(scope, flags: flags),
              let snapshot = try? JSONDecoder().decode(SyncSnapshot.self, from: data),
              !snapshot.favorites.isEmpty || !snapshot.recents.isEmpty else { return nil }
        return snapshot
    }

    /// Deletes the quarantine once it's past `legacyLifetime` (at launch and on returning to the
    /// foreground). A quarantine with no date (made by an earlier round of this build) starts
    /// its clock now.
    static func expireLegacy(flags: UserDefaults = .standard, now: Date = Date()) {
        guard flags.data(forKey: legacyQuarantineKey) != nil else { return }
        guard let made = flags.object(forKey: legacyQuarantinedAtKey) as? Date else {
            flags.set(now, forKey: legacyQuarantinedAtKey)
            return
        }
        if now.timeIntervalSince(made) >= legacyLifetime { discardLegacy(flags: flags) }
    }

    /// Deleting an account deletes the quarantine it was being offered (as the account signed in
    /// at the upgrade).
    static func discardLegacy(ownedBy accountID: String, flags: UserDefaults = .standard) {
        guard let owner = flags.string(forKey: legacyOwnerKey),
              UserDataScope.account(owner).key("legacy") == UserDataScope.account(accountID).key("legacy") else { return }
        discardLegacy(flags: flags)
    }

    // MARK: - Held places

    /// Accounts whose copy was kept on this device at a sign-out because it held places the
    /// server never got (a session that ended elsewhere, an edit during sign-out), and when.
    static let heldAccountsKey = "userData.heldAccounts"
    /// How long a held copy waits for its account to sign in again.
    static let heldLifetime: TimeInterval = 30 * 24 * 3600

    static func markHeld(_ accountID: String, flags: UserDefaults = .standard, now: Date = Date()) {
        var held = flags.dictionary(forKey: heldAccountsKey) ?? [:]
        held[accountID] = now
        flags.set(held, forKey: heldAccountsKey)
    }

    /// The account synced: nothing of it is held any more.
    static func releaseHeld(_ accountID: String, flags: UserDefaults = .standard) {
        guard var held = flags.dictionary(forKey: heldAccountsKey), held[accountID] != nil else { return }
        held[accountID] = nil
        flags.set(held, forKey: heldAccountsKey)
    }

    static func heldAccounts(flags: UserDefaults = .standard) -> [String: Date] {
        (flags.dictionary(forKey: heldAccountsKey) ?? [:]).compactMapValues { $0 as? Date }
    }

    /// Deletes held copies past `heldLifetime` (never the account open now), with `clear`
    /// (`clearAccount`, which also forgets the mark).
    static func expireHeld(except openAccount: String?, flags: UserDefaults = .standard, now: Date = Date(),
                           clear: (String) -> Void) {
        for (id, since) in heldAccounts(flags: flags) where id != openAccount && now.timeIntervalSince(since) >= heldLifetime {
            clear(id)
            releaseHeld(id, flags: flags)
        }
    }

    /// The guest, or the account that was signed in when the list was quarantined.
    static func mayImportLegacy(_ scope: UserDataScope, flags: UserDefaults = .standard) -> Bool {
        switch scope {
        case .guest:
            return true
        case .account:
            guard let owner = flags.string(forKey: legacyOwnerKey) else { return false }
            return scope.key("legacy") == UserDataScope.account(owner).key("legacy")
        }
    }

    /// Drops the quarantined list from this device without importing it.
    static func discardLegacy(flags: UserDefaults = .standard) {
        flags.removeObject(forKey: legacyQuarantineKey)
        flags.removeObject(forKey: legacyQuarantinedAtKey)
        flags.removeObject(forKey: legacyOwnerKey)
    }

    private static func decode<Item: Decodable>(_ data: Data?) -> [Item] {
        data.flatMap { try? JSONDecoder().decode([Item].self, from: $0) } ?? []
    }

    /// The guest places on this device, for the import offer.
    static func guestSnapshot(location: UserDataLocation = .live) -> SyncSnapshot {
        SyncSnapshot(favorites: guestFavorites(location), recents: guestRecents(location), updatedAt: Date())
    }

    /// Takes `imported` off the guest places, after they were added to an account. Only those
    /// entries, exactly as they were: a guest place added or edited since the offer was made
    /// (on another device) stays.
    static func removeFromGuest(_ imported: SyncSnapshot, location: UserDataLocation = .live) {
        let importedFavorites = Set(imported.favorites)
        let importedRecents = Set(imported.recents)
        let encoder = JSONEncoder()
        let favorites = guestFavorites(location).filter { !importedFavorites.contains($0) }
        let recents = guestRecents(location).filter { !importedRecents.contains($0) }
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

    /// Removes an account's copy from this device: its favorites and recents, its sync base,
    /// where its car was parked and its recent trips. (The coordinator also clears the widget's App Group keys.) The
    /// server copy is untouched; signing in again pulls the places back.
    static func clearAccount(_ accountID: String, location: UserDataLocation = .live, flags: UserDefaults = .standard) {
        let scope = UserDataScope.account(accountID)
        for base in dataKeys { location.accounts.removeObject(forKey: scope.key(base)) }
        clearParkedCar(accountID, location: location)
        // Its completed trips (`TripHistory`), which never leave the device either.
        TripHistory.erase(account: accountID, defaults: location.accounts)
        flags.removeObject(forKey: syncBaseKey(for: accountID))
        releaseHeld(accountID, flags: flags)
    }

    /// Removes the account's parked-car pin from this device. Never held over a sign-out, even
    /// when its places are: a pin isn't something the server is waiting to receive.
    static func clearParkedCar(_ accountID: String, location: UserDataLocation = .live) {
        let scope = UserDataScope.account(accountID)
        location.accounts.removeObject(forKey: scope.key(parkedCarKey))
        location.accounts.removeObject(forKey: scope.key(pendingArrivalKey))
    }
}
