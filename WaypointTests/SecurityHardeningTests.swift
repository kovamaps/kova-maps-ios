import CryptoKit
import MapKit
import SwiftUI
import XCTest
@testable import Waypoint

final class MemoryKV: KeyValueStore {
    var storage: [String: Data] = [:]
    func data(forKey defaultName: String) -> Data? { storage[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { storage[defaultName] = value as? Data }
    func removeObject(forKey defaultName: String) { storage[defaultName] = nil }
}

/// Where a fixture called `title` is: the same title is the same spot, others are blocks apart
/// (places merge by where they are, `PlaceIdentity.isSameSavedPlace`).
func spot(_ title: String) -> (latitude: Double, longitude: Double) {
    let hash = title.unicodeScalars.reduce(UInt32(2_166_136_261)) { ($0 ^ $1.value) &* 16_777_619 }
    return (40.7 + Double(hash % 997) * 0.002, -73.9 - Double(hash / 997 % 991) * 0.002)
}

func favorite(_ title: String, role: FavoritePlace.Role? = nil) -> FavoritePlace {
    let at = spot(title)
    var f = FavoritePlace(id: UUID(), title: title, subtitle: "\(title) St", latitude: at.latitude, longitude: at.longitude)
    f.role = role
    return f
}

func recent(_ title: String, minutesAgo: Double) -> RecentSearch {
    let at = spot(title)
    return RecentSearch(id: UUID(), title: title, subtitle: "\(title) Ave", latitude: at.latitude, longitude: at.longitude,
                        date: Date().addingTimeInterval(-minutesAgo * 60))
}

func encode<T: Encodable>(_ value: T) -> Data { try! JSONEncoder().encode(value) }

func guestKey(_ base: String) -> String { UserDataScope.guest.key(base) }

/// An account server in memory, with the real one's conditional write: a push replaces only
/// the revision it was pulled at. `holdPush` parks each push until `releasePush()`;
/// `interfere` runs once inside the next push, as another device writing first.
final class StubBackend: AccountBackend, @unchecked Sendable {
    let isConfigured: Bool
    var server = SyncSnapshot.empty
    /// nil: no row yet.
    var revision: Int?
    var failPush = false
    var holdPush = false
    var pushStarted = false
    var pushes = 0
    var interfere: (() -> Void)?
    /// What each push wrote, in order.
    var pushed: [SyncSnapshot] = []
    /// `deleteAccount(userID:)`: the ids asked for, and a hold like `holdPush`.
    var deleted: [String] = []
    var holdDelete = false
    var deleteStarted = false
    private var held: CheckedContinuation<Void, Never>?
    private var heldDelete: CheckedContinuation<Void, Never>?

    init(configured: Bool = true) { isConfigured = configured }

    func pull(for account: Account) async throws -> SyncSnapshot {
        var pulled = server
        pulled.revision = revision.map(String.init)
        return pulled
    }
    /// The server's clock, when it stamps a write itself (Tower 0027's clamp) instead of keeping
    /// the time sent.
    var stampsAt: Date?
    func push(_ snapshot: SyncSnapshot, for account: Account) async throws -> SyncPushReceipt {
        // "Started" only once the hold is in place, so a release right after can't miss it.
        if holdPush {
            await withCheckedContinuation { held = $0; pushStarted = true }
        } else {
            pushStarted = true
        }
        if failPush { throw URLError(.notConnectedToInternet) }
        if let interfere { self.interfere = nil; interfere() }
        guard snapshot.revision == revision.map(String.init) else { throw SyncError.conflict }
        pushes += 1
        pushed.append(snapshot)
        var stored = snapshot
        if let stampsAt { stored.updatedAt = stampsAt }
        server = stored
        let next = (revision ?? 0) + 1
        revision = next
        return SyncPushReceipt(updatedAt: stored.updatedAt, revision: String(next))
    }
    func releasePush() { held?.resume(); held = nil }
    func signInWithApple(idToken: String, nonce: String) async throws -> Account { Account(id: "x", provider: .apple) }
    func signInWithGoogle(idToken: String, accessToken: String, nonce: String) async throws -> Account { Account(id: "x", provider: .google) }
    /// What the server says of the stored session (`sessionState(for:)`).
    var sessionState = AccountSessionState.current
    /// The account the stored session belongs to; `signOut` and `endSessionNotOwned` remove it.
    var sessionOwner: String?
    /// Calls in order: "signOut", "endSessionNotOwned(<id or nil>)", "delete(<id>)".
    var events: [String] = []
    /// The Apple codes `deleteAccount` received.
    var appleCodes: [String?] = []
    /// Parks `signOut` (after the session is gone, like the SDK) until `releaseSignOut()`.
    var holdSignOut = false
    var signOutStarted = false
    private var heldSignOut: CheckedContinuation<Void, Never>?
    func signOut() async throws {
        events.append("signOut")
        sessionOwner = nil
        if holdSignOut {
            await withCheckedContinuation { heldSignOut = $0; signOutStarted = true }
        } else {
            signOutStarted = true
        }
    }
    func releaseSignOut() { heldSignOut?.resume(); heldSignOut = nil }
    /// Answers for the next calls, in order, before `sessionState` takes over.
    var sessionStates: [AccountSessionState] = []
    func sessionState(for account: Account) async -> AccountSessionState {
        sessionStates.isEmpty ? sessionState : sessionStates.removeFirst()
    }
    /// What the next `endSessionNotOwned` calls answer, in order (then true: settled).
    var reconcileResults: [Bool] = []
    @discardableResult
    func endSessionNotOwned(by accountID: String?) async -> Bool {
        events.append("endSessionNotOwned(\(accountID ?? "nil"))")
        if sessionOwner != accountID { sessionOwner = nil }
        return reconcileResults.isEmpty ? true : reconcileResults.removeFirst()
    }
    func deleteAccount(userID: String, appleAuthorizationCode: String?) async throws {
        events.append("delete(\(userID))")
        appleCodes.append(appleAuthorizationCode)
        if holdDelete {
            await withCheckedContinuation { heldDelete = $0; deleteStarted = true }
        } else {
            deleteStarted = true
        }
        deleted.append(userID)
    }
    func releaseDelete() { heldDelete?.resume(); heldDelete = nil }
    /// What `hasLinkedAppleIdentity` answers (nil: it throws, as offline), and the ids it was asked about.
    var linkedApple: Bool? = false
    var linkChecks: [String] = []
    func hasLinkedAppleIdentity(userID: String) async throws -> Bool {
        linkChecks.append(userID)
        guard let linkedApple else { throw URLError(.notConnectedToInternet) }
        return linkedApple
    }
}

// MARK: - Sign-in nonce

final class SignInNonceTests: XCTestCase {
    func testTheProviderGetsTheHashAndSupabaseTheRawValue() {
        XCTAssertEqual(SignInNonce(raw: "abc").hashed, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let nonce = SignInNonce.make()
        XCTAssertEqual(nonce.raw.count, 32)
        XCTAssertEqual(nonce.hashed, SHA256.hash(data: Data(nonce.raw.utf8)).map { String(format: "%02x", $0) }.joined())
        XCTAssertNotEqual(nonce.raw, nonce.hashed)
    }

    func testEveryNonceIsFresh() {
        let nonces = Set((0..<200).map { _ in SignInNonce.make().raw })
        XCTAssertEqual(nonces.count, 200)
        let allowed = CharacterSet(charactersIn: "0123456789ABCDEFGHIJKLMNOPQRSTUVXYZabcdefghijklmnopqrstuvwxyz-._")
        XCTAssertTrue(nonces.allSatisfy { $0.unicodeScalars.allSatisfy(allowed.contains) })
    }
}

// MARK: - Per-account local data

final class UserDataScopeTests: XCTestCase {
    private var flags: UserDefaults!
    private var suite: String!

    override func setUp() {
        super.setUp()
        suite = "UserDataScopeTests-\(UUID().uuidString)"
        flags = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        flags.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testEachAccountHasItsOwnKeys() {
        let base = UserDataVault.favoritesKey
        XCTAssertEqual(UserDataScope.guest.key(base), base + ".guest", "not the original key, which held whoever was signed in")
        XCTAssertEqual(UserDataScope.account("6F1C0A2E-1111-4222-8333-444455556666").key(base),
                       base + ".account.6f1c0a2e-1111-4222-8333-444455556666")
        XCTAssertNotEqual(UserDataScope.account("a").key(base), UserDataScope.account("b").key(base))
        // An id that isn't plain can't reach into another key.
        let odd = UserDataScope.account("../x y/\u{0}").key(base)
        XCTAssertTrue(odd.hasPrefix(base + ".account.h"))
        XCTAssertFalse(odd.contains("/"))
    }

    /// The upgrade: A saved places on an older build (one list for whoever used the app), then
    /// B signed in. Nobody gets A's list: not B's account, not the guest list, not the next
    /// person to sign in. It waits in quarantine until someone says it's theirs.
    @MainActor
    func testTheOldListIsQuarantinedNotGivenToAnyone() throws {
        let guest = MemoryKV(), accounts = MemoryKV()
        let location = UserDataLocation(guest: guest, accounts: accounts)
        let bob = Account(id: "6f1c0a2e-1111-4222-8333-444455556666", provider: .apple)
        flags.set(encode(bob), forKey: AccountStore.storageKey)
        flags.set(encode(SyncSnapshot.empty), forKey: UserDataVault.syncBaseKey(for: bob.id))
        let alicesOld = [favorite("Alice's home", role: .home), favorite("Alice's gym")]
        let alicesRecents = [recent("Alice's cafe", minutesAgo: 5)]
        guest.set(encode(alicesOld), forKey: UserDataVault.favoritesKey)
        guest.set(encode(alicesRecents), forKey: UserDataVault.recentsKey)

        UserDataVault.migrateIfNeeded(location: location, flags: flags)

        let bobScope = UserDataScope.account(bob.id)
        XCTAssertNil(accounts.data(forKey: bobScope.key(UserDataVault.favoritesKey)), "never assigned to whoever is signed in")
        XCTAssertTrue(UserDataVault.guestSnapshot(location: location).favorites.isEmpty, "nor shown as the guest list")
        XCTAssertTrue(UserDataVault.guestSnapshot(location: location).recents.isEmpty)
        XCTAssertNil(guest.data(forKey: guestKey(UserDataVault.favoritesKey)))
        XCTAssertNotNil(guest.data(forKey: UserDataVault.favoritesKey),
                        "the original keys stay: iCloud shares them with this person's devices that haven't migrated")
        XCTAssertNil(flags.data(forKey: UserDataVault.syncBaseKey(for: bob.id)),
                     "no base: the first sync is a union, Bob's places come back from the server")
        XCTAssertEqual(flags.string(forKey: UserDataVault.legacyOwnerKey), bob.id, "offered only to who was signed in then")
        let quarantined = try XCTUnwrap(UserDataVault.legacySnapshot(for: .account(bob.id), flags: flags))
        XCTAssertEqual(quarantined.favorites, alicesOld)
        XCTAssertEqual(quarantined.recents, alicesRecents)
        XCTAssertTrue(flags.bool(forKey: UserDataVault.migrationFlag))

        // Bob's stores open empty; no question pops up on its own.
        let accountStore = AccountStore(store: MemoryKV())
        accountStore.signIn(bob)
        let favorites = FavoritesStore(location: location, scope: bobScope, followsAccount: true)
        let recents = RecentSearchesStore(location: location, scope: bobScope, followsAccount: true)
        let coordinator = SyncCoordinator(favoritesStore: favorites, recentsStore: recents, accountStore: accountStore,
                                          backend: StubBackend(configured: false), baseDefaults: flags, location: location, clearWidget: {})
        XCTAssertNil(coordinator.pendingGuestImport, "nothing offered as if it were this phone's guest places")
        XCTAssertEqual(coordinator.legacyPlaces, .init(favorites: 2, recents: 1), "Profile can show it, for an explicit choice")
        XCTAssertTrue(favorites.favorites.isEmpty)
        XCTAssertTrue(recents.recents.isEmpty)

        // Bob signs out: the guest still sees nothing of Alice's.
        coordinator.clearDeviceCopy(of: bob)
        XCTAssertEqual(favorites.scope, .guest)
        XCTAssertTrue(favorites.favorites.isEmpty)
        XCTAssertTrue(recents.recents.isEmpty)

        // Carol, who signs in later, is never offered it and can't import it.
        let carol = Account(id: "cccccccc-1111-4222-8333-444455556666", provider: .google)
        accountStore.signIn(carol)
        XCTAssertNil(coordinator.legacyPlaces, "not offered to an account that signed in after the upgrade")
        coordinator.importLegacyPlaces()
        XCTAssertTrue(favorites.favorites.isEmpty)
        XCTAssertNotNil(flags.data(forKey: UserDataVault.legacyQuarantineKey), "still waiting for its owner")
        accountStore.signOut()

        // Signed out, the person holding the phone may take it (the guest list stays theirs alone).
        XCTAssertEqual(coordinator.legacyPlaces, .init(favorites: 2, recents: 1))

        // Alice's list was on Bob's phone under Bob: Bob may take it, by his own choice.
        accountStore.signIn(bob)
        XCTAssertTrue(favorites.favorites.isEmpty)
        coordinator.importLegacyPlaces()
        XCTAssertEqual(favorites.favorites.map(\.title), ["Alice's home", "Alice's gym"])
        XCTAssertEqual(recents.recents.map(\.title), ["Alice's cafe"])
        XCTAssertNil(UserDataVault.legacySnapshot(for: .account(bob.id), flags: flags), "imported once, then gone")
        XCTAssertNil(UserDataVault.legacySnapshot(for: .guest, flags: flags))
        XCTAssertNil(coordinator.legacyPlaces)
        accountStore.signOut()

        // Once only: places saved later are never quarantined.
        guest.set(encode([favorite("Later")]), forKey: UserDataVault.favoritesKey)
        UserDataVault.migrateIfNeeded(location: location, flags: flags)
        XCTAssertNil(UserDataVault.legacySnapshot(for: .guest, flags: flags))
    }

    func testMigrationNeverOverwritesAnAccountCopy() throws {
        let guest = MemoryKV(), accounts = MemoryKV()
        let account = Account(id: "acct-1", provider: .google)
        flags.set(encode(account), forKey: AccountStore.storageKey)
        let existing = [favorite("Mine")]
        accounts.set(encode(existing), forKey: UserDataScope.account(account.id).key(UserDataVault.favoritesKey))
        guest.set(encode([favorite("Old")]), forKey: UserDataVault.favoritesKey)
        UserDataVault.migrateIfNeeded(location: UserDataLocation(guest: guest, accounts: accounts), flags: flags)
        XCTAssertEqual(try JSONDecoder().decode([FavoritePlace].self, from: XCTUnwrap(accounts.data(forKey: UserDataScope.account(account.id).key(UserDataVault.favoritesKey)))), existing)
    }

    @MainActor
    func testSignedOutTheOldListIsQuarantinedToo() throws {
        let guest = MemoryKV(), accounts = MemoryKV()
        let location = UserDataLocation(guest: guest, accounts: accounts)
        let old = [favorite("Home")]
        guest.set(encode(old), forKey: UserDataVault.favoritesKey)
        UserDataVault.migrateIfNeeded(location: location, flags: flags)
        XCTAssertNil(guest.data(forKey: guestKey(UserDataVault.favoritesKey)), "not the guest list: the guest may not be its owner")
        XCTAssertNotNil(guest.data(forKey: UserDataVault.favoritesKey), "the original is left alone")
        XCTAssertTrue(accounts.storage.isEmpty)
        XCTAssertEqual(UserDataVault.legacySnapshot(for: .guest, flags: flags)?.favorites, old)
        XCTAssertNil(flags.string(forKey: UserDataVault.legacyOwnerKey))
        XCTAssertNil(UserDataVault.legacySnapshot(for: .account("someone-later"), flags: flags),
                     "nobody was signed in at the upgrade: only the guest is offered it")

        // The guest says they're theirs: into the guest list. Or deletes them.
        let favorites = FavoritesStore(location: location, scope: .guest, followsAccount: false)
        let recents = RecentSearchesStore(location: location, scope: .guest, followsAccount: false)
        let coordinator = SyncCoordinator(favoritesStore: favorites, recentsStore: recents, accountStore: AccountStore(store: MemoryKV()),
                                          backend: StubBackend(configured: false), baseDefaults: flags, location: location, clearWidget: {})
        XCTAssertTrue(favorites.favorites.isEmpty)
        coordinator.discardLegacyPlaces()
        XCTAssertNil(UserDataVault.legacySnapshot(for: .guest, flags: flags))
        XCTAssertNil(coordinator.legacyPlaces)
        XCTAssertTrue(favorites.favorites.isEmpty, "discarded, never shown")
    }

    func testStoresOpenOnlyTheirScope() {
        let guest = MemoryKV(), accounts = MemoryKV()
        let location = UserDataLocation(guest: guest, accounts: accounts)
        let store = FavoritesStore(location: location, scope: .guest, followsAccount: false)
        store.applySynced([favorite("Guest place")])

        store.switchScope(to: .account("a"))
        XCTAssertTrue(store.favorites.isEmpty, "an account never sees the guest list")
        store.applySynced([favorite("A's place")])
        store.switchScope(to: .account("b"))
        XCTAssertTrue(store.favorites.isEmpty, "nor another account's")
        store.switchScope(to: .guest)
        XCTAssertEqual(store.favorites.map(\.title), ["Guest place"])
        XCTAssertNotNil(accounts.data(forKey: UserDataScope.account("a").key(UserDataVault.favoritesKey)))
        XCTAssertNil(guest.data(forKey: UserDataScope.account("a").key(UserDataVault.favoritesKey)), "account copies stay off iCloud")

        let recents = RecentSearchesStore(location: location, scope: .account("a"), followsAccount: false)
        recents.applySynced([recent("A", minutesAgo: 1)])
        recents.switchScope(to: .guest)
        XCTAssertTrue(recents.recents.isEmpty)
    }

    func testImportKeepsTheAccountsVersionAndItsHome() {
        let home = favorite("Apartment", role: .home)
        let mine = [home, favorite("Gym")]
        var duplicate = favorite("Gym")
        duplicate.customTitle = "Guest edit"
        let incoming = [favorite("Parents", role: .home), duplicate, favorite("Library")]
        let merged = FavoritesStore.merging(mine, with: incoming)
        XCTAssertEqual(merged.map(\.title), ["Apartment", "Gym", "Parents", "Library"])
        XCTAssertEqual(merged.filter { $0.role == .home }.map(\.title), ["Apartment"])
        XCTAssertEqual(merged.first { $0.title == "Gym" }?.customTitle, "Guest edit",
                       "a guest import fills a detail the account's copy lacks")

        let r = RecentSearchesStore.merging([recent("A", minutesAgo: 10), recent("B", minutesAgo: 30)],
                                            with: [recent("C", minutesAgo: 20), recent("A", minutesAgo: 1)] + (0..<12).map { recent("X\($0)", minutesAgo: 100 + Double($0)) })
        XCTAssertEqual(r.count, RecentSearchesStore.maxCount)
        XCTAssertEqual(Array(r.map(\.title).prefix(3)), ["A", "C", "B"], "newest first, one per place")
    }

    // MARK: - Import identity

    /// A saved address, as an address card saves it (empty subtitle, full address kept).
    private func address(_ street: String, _ full: String, _ latitude: Double, _ longitude: Double) -> FavoritePlace {
        FavoritePlace(id: UUID(), title: street, subtitle: "", latitude: latitude, longitude: longitude,
                      isAddress: true, address: full)
    }

    /// Two "100 Main St" in different towns are two places: the import keeps both, and only
    /// what the account really holds comes off the guest list.
    @MainActor
    func testTwoMainStreetsInDifferentTownsBothSurviveTheImport() throws {
        let illinois = address("100 Main St", "100 Main St, Springfield, IL 62701", 39.80, -89.65)
        let massachusetts = address("100 Main St", "100 Main St, Springfield, MA 01103", 42.10, -72.59)
        XCTAssertFalse(illinois.isSamePlace(as: massachusetts))
        let merged = FavoritesStore.merging([illinois], with: [massachusetts])
        XCTAssertEqual(merged.map(\.address), [illinois.address, massachusetts.address])

        // The same building renamed a few metres off (its full address agrees): still the same
        // place, not a duplicate. A full address that disagrees is another door, so it's added:
        // a guest copy skipped for it would stay on the guest list and be offered again.
        let again = address("100 Main Street", "100 Main St, Springfield, IL 62701", 39.80005, -89.65)
        XCTAssertEqual(FavoritesStore.merging([illinois], with: [again]).count, 1)
        let otherDoor = address("102 Main St", "102 Main St, Springfield, IL 62701", 39.80005, -89.65)
        XCTAssertEqual(FavoritesStore.merging([illinois], with: [otherDoor]).count, 2)

        // Recents too: an address's subtitle is empty, so where it is tells them apart.
        let r1 = RecentSearch(id: UUID(), title: "100 Main St", subtitle: "", latitude: 39.80, longitude: -89.65, date: Date())
        let r2 = RecentSearch(id: UUID(), title: "100 Main St", subtitle: "", latitude: 42.10, longitude: -72.59,
                              date: Date().addingTimeInterval(-60))
        XCTAssertEqual(RecentSearchesStore.merging([r1], with: [r2]).count, 2)

        // End to end: the guest's Massachusetts address and recent go into the account that
        // already holds Illinois, and come off the guest list once the account has them.
        let guest = MemoryKV(), accounts = MemoryKV()
        let location = UserDataLocation(guest: guest, accounts: accounts)
        let favorites = FavoritesStore(location: location, scope: .guest, followsAccount: true)
        let recents = RecentSearchesStore(location: location, scope: .guest, followsAccount: true)
        favorites.applySynced([massachusetts])
        recents.applySynced([r2])
        let accountStore = AccountStore(store: MemoryKV())
        let coordinator = SyncCoordinator(favoritesStore: favorites, recentsStore: recents, accountStore: accountStore,
                                          backend: StubBackend(configured: false), baseDefaults: flags, location: location,
                                          clearWidget: {}, clearFeedback: { _ in })
        favorites.onChange = nil
        recents.onChange = nil
        let account = Account(id: "11111111-aaaa-4bbb-8ccc-333333333333", provider: .apple)
        let offered = UserDataVault.guestSnapshot(location: location)
        accountStore.signIn(account)
        defer { accountStore.signOut() }
        favorites.applySynced([illinois])
        recents.applySynced([r1])
        coordinator.offerGuestImport(offered)
        coordinator.importGuestData()
        XCTAssertEqual(Set(favorites.favorites.compactMap(\.address)), [illinois.address!, massachusetts.address!])
        XCTAssertEqual(recents.recents.count, 2)
        XCTAssertNil(guest.data(forKey: guestKey(UserDataVault.favoritesKey)), "held by the account now: off the guest list")
        XCTAssertNil(guest.data(forKey: guestKey(UserDataVault.recentsKey)))
    }

    /// Only an entry the account holds (itself or the same place) is cleared from the guest list:
    /// a distinct address the account doesn't have stays.
    func testAGuestEntryTheAccountDoesntHoldIsNeverCleared() {
        let illinois = address("100 Main St", "100 Main St, Springfield, IL 62701", 39.80, -89.65)
        let massachusetts = address("100 Main St", "100 Main St, Springfield, MA 01103", 42.10, -72.59)
        let r1 = RecentSearch(id: UUID(), title: "100 Main St", subtitle: "", latitude: 39.80, longitude: -89.65, date: Date())
        let r2 = RecentSearch(id: UUID(), title: "100 Main St", subtitle: "", latitude: 42.10, longitude: -72.59, date: Date())
        let offered = SyncSnapshot(favorites: [massachusetts], recents: [r2], updatedAt: Date())
        let kept = SyncCoordinator.kept(offered, favorites: [illinois], recents: [r1])
        XCTAssertTrue(kept.favorites.isEmpty)
        XCTAssertTrue(kept.recents.isEmpty)
        let held = SyncCoordinator.kept(offered, favorites: [illinois, massachusetts], recents: [r1, r2])
        XCTAssertEqual(held.favorites.map(\.id), [massachusetts.id])
        XCTAssertEqual(held.recents.map(\.id), [r2.id])
    }

    @MainActor
    func testSignInOffersTheGuestPlacesAndSignOutClearsTheAccount() throws {
        let guest = MemoryKV(), accounts = MemoryKV()
        let location = UserDataLocation(guest: guest, accounts: accounts)
        let favorites = FavoritesStore(location: location, scope: .guest, followsAccount: true)
        let recents = RecentSearchesStore(location: location, scope: .guest, followsAccount: true)
        favorites.applySynced([favorite("Guest cafe")])
        recents.applySynced([recent("Guest search", minutesAgo: 3)])
        let accountStore = AccountStore(store: MemoryKV())
        var widgetCleared = 0
        let coordinator = SyncCoordinator(favoritesStore: favorites, recentsStore: recents, accountStore: accountStore,
                                          backend: StubBackend(configured: false), baseDefaults: flags, location: location,
                                          clearWidget: { widgetCleared += 1 })
        // No pushes to a real server from a test.
        favorites.onChange = nil
        recents.onChange = nil

        let account = Account(id: "11111111-aaaa-4bbb-8ccc-222222222222", provider: .apple)
        let guestSnapshot = UserDataVault.guestSnapshot(location: location)
        accountStore.signIn(account)
        defer { accountStore.signOut() }
        XCTAssertEqual(favorites.scope, .account(account.id))
        XCTAssertTrue(favorites.favorites.isEmpty, "nothing is merged without asking")

        coordinator.offerGuestImport(guestSnapshot)
        XCTAssertEqual(coordinator.pendingGuestImport, .init(favorites: 1, recents: 1))
        coordinator.importGuestData()
        XCTAssertNil(coordinator.pendingGuestImport)
        XCTAssertEqual(favorites.favorites.map(\.title), ["Guest cafe"])
        XCTAssertEqual(recents.recents.map(\.title), ["Guest search"])
        XCTAssertNil(guest.data(forKey: guestKey(UserDataVault.favoritesKey)), "imported places leave the guest list")

        flags.set(encode(SyncSnapshot.empty), forKey: UserDataVault.syncBaseKey(for: account.id))
        coordinator.clearDeviceCopy(of: account)
        XCTAssertFalse(accountStore.isSignedIn)
        XCTAssertEqual(favorites.scope, .guest)
        XCTAssertNil(accounts.data(forKey: UserDataScope.account(account.id).key(UserDataVault.favoritesKey)))
        XCTAssertNil(accounts.data(forKey: UserDataScope.account(account.id).key(UserDataVault.recentsKey)))
        XCTAssertNil(flags.data(forKey: UserDataVault.syncBaseKey(for: account.id)))
        XCTAssertEqual(widgetCleared, 1)
    }

    @MainActor
    func testDecliningLeavesTheGuestPlacesAlone() {
        let guest = MemoryKV(), accounts = MemoryKV()
        let location = UserDataLocation(guest: guest, accounts: accounts)
        let favorites = FavoritesStore(location: location, scope: .guest, followsAccount: false)
        let recents = RecentSearchesStore(location: location, scope: .guest, followsAccount: false)
        favorites.applySynced([favorite("Guest cafe")])
        let coordinator = SyncCoordinator(favoritesStore: favorites, recentsStore: recents, accountStore: AccountStore(store: MemoryKV()),
                                          backend: StubBackend(configured: false), baseDefaults: flags, location: location, clearWidget: {})
        coordinator.offerGuestImport(UserDataVault.guestSnapshot(location: location))
        coordinator.declineGuestImport()
        XCTAssertNil(coordinator.pendingGuestImport)
        XCTAssertNotNil(guest.data(forKey: guestKey(UserDataVault.favoritesKey)))
        coordinator.offerGuestImport(.empty)
        XCTAssertNil(coordinator.pendingGuestImport, "nothing to offer, no question")
    }
}

extension UserDataScopeTests {
    @MainActor
    private func signedIn(backend: StubBackend, places: [FavoritePlace]) -> (SyncCoordinator, FavoritesStore, Account, MemoryKV) {
        let guest = MemoryKV(), accounts = MemoryKV()
        let location = UserDataLocation(guest: guest, accounts: accounts)
        let account = Account(id: "22222222-aaaa-4bbb-8ccc-333333333333", provider: .apple)
        let accountStore = AccountStore(store: MemoryKV())
        accountStore.signIn(account)
        let favorites = FavoritesStore(location: location, scope: .account(account.id), followsAccount: true)
        let recents = RecentSearchesStore(location: location, scope: .account(account.id), followsAccount: true)
        favorites.applySynced(places)
        let coordinator = SyncCoordinator(favoritesStore: favorites, recentsStore: recents, accountStore: accountStore,
                                          backend: backend, baseDefaults: flags, location: location, clearWidget: {})
        return (coordinator, favorites, account, accounts)
    }

    /// Runs passes until one completes (the launch pass `init` starts may be running).
    @MainActor
    private func settle(_ coordinator: SyncCoordinator) async {
        for _ in 0..<200 {
            if await coordinator.sync() { return }
            await Task.yield()
        }
        XCTFail("sync never completed")
    }

    @MainActor
    func testASyncInFlightAtSignOutWritesNothingBack() async throws {
        let backend = StubBackend()
        let mine = favorite("Mine")
        let (coordinator, favorites, account, accounts) = signedIn(backend: backend, places: [mine])
        await settle(coordinator)
        backend.holdPush = true
        backend.pushStarted = false
        favorites.applySynced([mine, favorite("New")])
        let pass = Task { await coordinator.sync() }
        for _ in 0..<1000 where !backend.pushStarted { await Task.yield() }
        XCTAssertTrue(backend.pushStarted)

        coordinator.clearDeviceCopy(of: account)
        backend.releasePush()
        let completed = await pass.value
        XCTAssertFalse(completed)
        XCTAssertNil(flags.data(forKey: UserDataVault.syncBaseKey(for: account.id)),
                     "a base written back now would read the server's places as deleted at the next sign-in")
        XCTAssertNil(accounts.data(forKey: UserDataScope.account(account.id).key(UserDataVault.favoritesKey)))
        XCTAssertEqual(favorites.scope, .guest)
    }

    @MainActor
    func testSignOutKeepsPlacesTheServerNeverGot() async throws {
        // Offline: the last sync can't land.
        let offline = StubBackend()
        let (coordinator, _, account, accounts) = signedIn(backend: offline, places: [favorite("Unsynced")])
        offline.failPush = true
        let outcome = await coordinator.signOut()
        XCTAssertEqual(outcome, .wouldDiscardUnsynced)
        XCTAssertTrue(coordinator.isSignedIn)
        XCTAssertNotNil(accounts.data(forKey: UserDataScope.account(account.id).key(UserDataVault.favoritesKey)))

        let forced = await coordinator.signOut(discardingUnsynced: true)
        XCTAssertEqual(forced, .signedOut)
        XCTAssertFalse(coordinator.isSignedIn)
        XCTAssertNil(accounts.data(forKey: UserDataScope.account(account.id).key(UserDataVault.favoritesKey)))
    }

    @MainActor
    func testSignOutWithNoServerAsksBeforeDeleting() async {
        let (coordinator, _, _, _) = signedIn(backend: StubBackend(configured: false), places: [favorite("Local only")])
        let outcome = await coordinator.signOut()
        XCTAssertEqual(outcome, .wouldDiscardUnsynced)
        XCTAssertTrue(coordinator.isSignedIn)
        _ = await coordinator.signOut(discardingUnsynced: true)
    }

    @MainActor
    func testSignOutAfterAGoodSyncJustSignsOut() async {
        let backend = StubBackend()
        let (coordinator, _, account, accounts) = signedIn(backend: backend, places: [favorite("Saved")])
        let outcome = await coordinator.signOut()
        XCTAssertEqual(outcome, .signedOut)
        XCTAssertEqual(backend.server.favorites.map(\.title), ["Saved"], "the final sync carried it to the server")
        XCTAssertNil(accounts.data(forKey: UserDataScope.account(account.id).key(UserDataVault.favoritesKey)))
        XCTAssertNil(flags.data(forKey: UserDataVault.syncBaseKey(for: account.id)))
    }

    /// What the guest list holds when the person says yes is what's imported (and taken off it),
    /// not the copy from when the question went up.
    @MainActor
    func testImportTakesTheGuestListAsItIsWhenConfirmed() throws {
        let guest = MemoryKV(), accounts = MemoryKV()
        let location = UserDataLocation(guest: guest, accounts: accounts)
        let offered = favorite("Offered")
        guest.set(encode([offered]), forKey: guestKey(UserDataVault.favoritesKey))
        let accountStore = AccountStore(store: MemoryKV())
        let favorites = FavoritesStore(location: location, scope: .guest, followsAccount: true)
        let recents = RecentSearchesStore(location: location, scope: .guest, followsAccount: true)
        let coordinator = SyncCoordinator(favoritesStore: favorites, recentsStore: recents, accountStore: accountStore,
                                          backend: StubBackend(configured: false), baseDefaults: flags, location: location, clearWidget: {})
        accountStore.signIn(Account(id: "33333333-aaaa-4bbb-8ccc-444444444444", provider: .google))
        defer { accountStore.signOut() }
        coordinator.offerGuestImport(UserDataVault.guestSnapshot(location: location))
        // While the question is up, another device adds a guest place through iCloud.
        let later = favorite("Added elsewhere")
        guest.set(encode([offered, later]), forKey: guestKey(UserDataVault.favoritesKey))
        coordinator.importGuestData()
        XCTAssertEqual(favorites.favorites.map(\.title), ["Offered", "Added elsewhere"])
        XCTAssertTrue(UserDataVault.guestSnapshot(location: location).favorites.isEmpty)
    }

    @MainActor
    func testImportLeavesWhatTheAccountDidNotKeep() throws {
        let guest = MemoryKV(), accounts = MemoryKV()
        let location = UserDataLocation(guest: guest, accounts: accounts)
        let account = Account(id: "44444444-aaaa-4bbb-8ccc-555555555555", provider: .apple)
        let scope = UserDataScope.account(account.id)
        let accountStore = AccountStore(store: MemoryKV())
        accountStore.signIn(account)
        let favorites = FavoritesStore(location: location, scope: scope, followsAccount: false)
        let recents = RecentSearchesStore(location: location, scope: scope, followsAccount: false)
        // Ten newer recents: an older guest recent doesn't make the cut.
        recents.applySynced((0..<RecentSearchesStore.maxCount).map { recent("New \($0)", minutesAgo: Double($0)) })
        let oldRecent = recent("Old search", minutesAgo: 600)
        var edited = favorite("Bakery")
        guest.set(encode([edited]), forKey: guestKey(UserDataVault.favoritesKey))
        guest.set(encode([oldRecent]), forKey: guestKey(UserDataVault.recentsKey))
        let coordinator = SyncCoordinator(favoritesStore: favorites, recentsStore: recents, accountStore: accountStore,
                                          backend: StubBackend(configured: false), baseDefaults: flags, location: location, clearWidget: {})
        coordinator.offerGuestImport(UserDataVault.guestSnapshot(location: location))
        // Renamed on another device while the question was up.
        edited.customTitle = "Best bakery"
        guest.set(encode([edited]), forKey: guestKey(UserDataVault.favoritesKey))
        coordinator.importGuestData()

        XCTAssertEqual(favorites.favorites.map(\.displayTitle), ["Best bakery"], "imported as it is now")
        XCTAssertFalse(recents.recents.contains { $0.title == "Old search" })
        let left = UserDataVault.guestSnapshot(location: location)
        XCTAssertEqual(left.recents, [oldRecent], "trimmed out of the account: kept as a guest place")
        XCTAssertTrue(left.favorites.isEmpty, "kept by the account: off the guest list")
    }

    @MainActor
    func testAnEditDuringTheFinalPushIsSyncedOrAskedAbout() async throws {
        for secondPushFails in [false, true] {
            let backend = StubBackend()
            let mine = favorite("Mine")
            let (coordinator, favorites, account, accounts) = signedIn(backend: backend, places: [mine])
            await settle(coordinator)
            favorites.applySynced([mine, favorite("Before sign-out")])
            backend.holdPush = true
            backend.pushStarted = false
            let signingOut = Task { await coordinator.signOut() }
            for _ in 0..<1000 where !backend.pushStarted { await Task.yield() }
            XCTAssertTrue(backend.pushStarted)
            // Saved while sign-out's push is with the server.
            favorites.applySynced(favorites.favorites + [favorite("Late edit")])
            backend.holdPush = false
            backend.failPush = secondPushFails
            backend.releasePush()
            // The held push resumes into `failPush` too when the second one is meant to fail;
            // either way the late edit must not be wiped without asking.
            let outcome = await signingOut.value
            if secondPushFails {
                XCTAssertEqual(outcome, .wouldDiscardUnsynced)
                XCTAssertTrue(coordinator.isSignedIn)
                XCTAssertNotNil(accounts.data(forKey: UserDataScope.account(account.id).key(UserDataVault.favoritesKey)))
                _ = await coordinator.signOut(discardingUnsynced: true)
            } else {
                XCTAssertEqual(outcome, .signedOut)
                XCTAssertTrue(backend.server.favorites.contains { $0.title == "Late edit" }, "a second pass carried it to the server")
            }
        }
    }

    @MainActor
    func testTwoDevicesSyncingAtOnceKeepBothAdditions() async throws {
        let backend = StubBackend()
        let mine = favorite("Mine")
        let (coordinator, favorites, _, _) = signedIn(backend: backend, places: [mine])
        await settle(coordinator)
        let fromPhone = favorite("Added on this phone")
        let fromTablet = favorite("Added on the iPad")
        favorites.applySynced([mine, fromPhone])
        // The iPad pushes between this phone's pull and push. `@Sendable`: the backend runs it
        // off the main actor.
        backend.interfere = { @Sendable in
            backend.server.favorites.append(fromTablet)
            backend.revision = (backend.revision ?? 0) + 1
        }
        await settle(coordinator)
        XCTAssertEqual(Set(backend.server.favorites.map(\.title)), ["Mine", "Added on this phone", "Added on the iPad"],
                       "the losing push merged the winner's copy instead of overwriting it")
        XCTAssertEqual(Set(favorites.favorites.map(\.title)), ["Mine", "Added on this phone", "Added on the iPad"])
    }

    // MARK: - Import identity by position

    private func place(_ title: String, _ subtitle: String, _ latitude: Double, _ longitude: Double) -> FavoritePlace {
        FavoritePlace(id: UUID(), title: title, subtitle: subtitle, latitude: latitude, longitude: longitude)
    }

    /// Two branches with one name and subtitle, miles apart, are two places: the import keeps the
    /// guest's, and the account's other branch never clears it from the guest list.
    func testSameNamedBranchesFarApartAreTwoPlaces() {
        let downtown = place("Joe's Coffee", "Coffee shop", 40.7128, -74.0060)
        let uptown = place("Joe's Coffee", "Coffee shop", 40.8075, -73.9626)
        XCTAssertFalse(downtown.isSamePlace(as: uptown))
        XCTAssertEqual(FavoritesStore.merging([downtown], with: [uptown]).map(\.id), [downtown.id, uptown.id])
        let offered = SyncSnapshot(favorites: [uptown], recents: [], updatedAt: Date())
        XCTAssertTrue(SyncCoordinator.kept(offered, favorites: [downtown], recents: []).favorites.isEmpty)

        let r1 = RecentSearch(id: UUID(), title: "Joe's Coffee", subtitle: "Coffee shop", latitude: 40.7128, longitude: -74.0060, date: Date())
        let r2 = RecentSearch(id: UUID(), title: "Joe's Coffee", subtitle: "Coffee shop", latitude: 40.8075, longitude: -73.9626,
                              date: Date().addingTimeInterval(-60))
        XCTAssertEqual(RecentSearchesStore.merging([r1], with: [r2]).count, 2)
        XCTAssertTrue(SyncCoordinator.kept(SyncSnapshot(favorites: [], recents: [r2], updatedAt: Date()), favorites: [], recents: [r1])
            .recents.isEmpty)
    }

    /// An address the geocoder renamed at the same spot is one place: imported once, not twice,
    /// and the guest's copy, not exactly the account's, stays on the guest list. Two businesses
    /// under different names at one spot are two: both imported, and the guest's comes off.
    func testARenamedAddressAtTheSameSpotIsImportedOnce() {
        let a1 = address("100 Main St", "100 Main St, Springfield, IL 62701", 40.75360, -73.98380)
        let a2 = address("100 Main Street", "100 Main St, Springfield, IL 62701", 40.75362, -73.98381)
        XCTAssertTrue(a1.isSamePlace(as: a2))
        XCTAssertEqual(FavoritesStore.merging([a1], with: [a2]).map(\.id), [a1.id])
        XCTAssertTrue(SyncCoordinator.kept(SyncSnapshot(favorites: [a2], recents: [], updatedAt: Date()), favorites: [a1], recents: [])
            .favorites.isEmpty, "a renamed copy is not this exact place")
        // Left on the guest list, it's offered as a choice rather than at every sign-in.
        XCTAssertEqual(SyncCoordinator.conflicting([a2], favorites: [a1]), [a2])
        // "Use This Phone's Version": the account's copy is shown under the guest copy's name,
        // after which it holds it and the guest copy comes off.
        let taken = FavoritesStore.takingDetails([a1], from: [a2])
        XCTAssertEqual(taken.map(\.id), [a1.id], "nothing added or removed")
        XCTAssertEqual(taken.first?.title, "100 Main St")
        XCTAssertEqual(taken.first?.displayTitle, "100 Main Street")
        XCTAssertEqual(SyncCoordinator.kept(SyncSnapshot(favorites: [a2], recents: [], updatedAt: Date()), favorites: taken, recents: [])
            .favorites, [a2])
        XCTAssertTrue(SyncCoordinator.conflicting([a2], favorites: taken).isEmpty)
        XCTAssertEqual(FavoritesStore.takingDetails(taken, from: [a2]), taken, "a second time changes nothing")
        // Full addresses that disagree are two buildings, even at one spot.
        let corner = address("100 Main Street", "2 Oak Ave, Springfield, IL 62701", 40.75362, -73.98381)
        XCTAssertFalse(a1.isSamePlace(as: corner))
        XCTAssertEqual(FavoritesStore.merging([a1], with: [corner]).map(\.id), [a1.id, corner.id])

        let f1 = place("Bryant Park", "New York, NY", 40.75360, -73.98380)
        let f2 = place("Bryant Park Grill", "25 W 40th St", 40.75362, -73.98381)
        XCTAssertFalse(f1.isSamePlace(as: f2))
        XCTAssertEqual(FavoritesStore.merging([f1], with: [f2]).map(\.id), [f1.id, f2.id])
        XCTAssertEqual(SyncCoordinator.kept(SyncSnapshot(favorites: [f2], recents: [], updatedAt: Date()),
                                            favorites: [f1, f2], recents: []).favorites, [f2])
        XCTAssertTrue(SyncCoordinator.conflicting([f2], favorites: [f1]).isEmpty, "two businesses are never a choice")
        XCTAssertEqual(FavoritesStore.takingDetails([f1], from: [f2]), [f1], "nor given each other's details")
        let r1 = RecentSearch(id: UUID(), title: "Bryant Park", subtitle: "New York, NY", latitude: 40.75360, longitude: -73.98380, date: Date())
        let r2 = RecentSearch(id: UUID(), title: "Bryant Park Grill", subtitle: "25 W 40th St", latitude: 40.75362, longitude: -73.98381,
                              date: Date().addingTimeInterval(-60))
        XCTAssertEqual(RecentSearchesStore.merging([r1], with: [r2]).map(\.id), [r1.id, r2.id])
    }

    // MARK: - Round 16: the same-spot path picks one account address

    /// A saved address whose full address may be unknown (`SearchResult.addressLine` can be nil).
    private func spot(_ street: String, _ full: String?, _ metresNorth: Double = 0) -> FavoritePlace {
        FavoritePlace(id: UUID(), title: street, subtitle: "", latitude: 40.75360 + metresNorth / 111_000,
                      longitude: -73.98380, isAddress: true, address: full)
    }

    /// M1: a guest address whose unknown full address agrees with two account addresses seven
    /// metres apart ("100 Main St" and "102 Main St") is ambiguous. It renames neither (the first
    /// match used to become "100 Main Street"), isn't offered as a choice, and is added as its own
    /// favorite, after which it comes off the guest list: nothing is lost or offered again.
    @MainActor
    func testAnAmbiguousGuestAddressRenamesNoNeighbour() {
        let a102 = spot("102 Main St", "102 Main St, Springfield, IL 62701", 7)
        let a100 = spot("100 Main St", "100 Main St, Springfield, IL 62701")
        let guest = spot("100 Main Street", nil, 0.5)
        XCTAssertTrue(guest.isSameAddressSpot(as: a102) && guest.isSameAddressSpot(as: a100), "the premise: both agree")
        let account = [a102, a100]
        XCTAssertNil(guest.sameSpotMatch(in: account), "ambiguous")
        XCTAssertNil(SyncCoordinator.accountCopy(of: guest, in: account))
        XCTAssertTrue(SyncCoordinator.conflicting([guest], favorites: account).isEmpty, "no prompt that names neither")
        XCTAssertEqual(FavoritesStore.takingDetails(account, from: [guest]), account, "neither is renamed")

        let merged = FavoritesStore.merging(account, with: [guest])
        XCTAssertEqual(merged.map(\.id), [a102.id, a100.id, guest.id], "added as its own, as the strict rule says")
        XCTAssertEqual(merged.prefix(2).map(\.displayTitle), ["102 Main St", "100 Main St"])
        let offered = SyncSnapshot(favorites: [guest], recents: [], updatedAt: Date())
        XCTAssertEqual(SyncCoordinator.kept(offered, favorites: merged, recents: []).favorites, [guest], "comes off")
        XCTAssertTrue(SyncCoordinator.conflicting([guest], favorites: merged).isEmpty, "and isn't offered again")

        // Its full address picks one: only "100 Main St" is offered, named, and renamed.
        let known = spot("100 Main Street", "100 Main St, Springfield, IL 62701", 0.5)
        XCTAssertEqual(known.sameSpotMatch(in: account), a100)
        XCTAssertEqual(FavoritesStore.merging(account, with: [known]), account, "skipped for 100 Main St")
        XCTAssertEqual(SyncCoordinator.conflicting([known], favorites: account), [known])
        XCTAssertEqual(SyncCoordinator.accountCopy(of: known, in: account)?.id, a100.id)
        let taken = FavoritesStore.takingDetails(account, from: [known])
        XCTAssertEqual(taken.map(\.displayTitle), ["102 Main St", "100 Main Street"], "the neighbour is untouched")
        XCTAssertEqual(SyncCoordinator.kept(SyncSnapshot(favorites: [known], recents: [], updatedAt: Date()),
                                            favorites: taken, recents: []).favorites, [known])
        XCTAssertTrue(SyncCoordinator.conflicting([known], favorites: taken).isEmpty)

        // So does its shown name: a nil-address "102 Main St" is the account's "102 Main St", held as is.
        let named = spot("102 Main St", nil, 6)
        XCTAssertEqual(named.sameSpotMatch(in: account), a102)
        XCTAssertEqual(SyncCoordinator.kept(SyncSnapshot(favorites: [named], recents: [], updatedAt: Date()),
                                            favorites: account, recents: []).favorites, [named])

        // The prompt names the favorite it changes.
        let conflict = SyncCoordinator.GuestConflict(favorites: [known], accountNames: ["100 Main St"], spots: [:])
        XCTAssertEqual(ProfileSheet.guestConflictMessage(conflict),
                       "\u{201C}100 Main Street\u{201D} is already in your account as \u{201C}100 Main St\u{201D}.")
        var gym = place("Gym", "Oak St", 40.75, -73.90)
        gym.emoji = "🏋️"
        let two = SyncCoordinator.GuestConflict(favorites: [known, gym], accountNames: ["100 Main St", "Gym"], spots: [:])
        XCTAssertEqual(ProfileSheet.guestConflictMessage(two),
                       "2 favorites are already in your account under another name: "
                       + "\u{201C}100 Main Street\u{201D} as \u{201C}100 Main St\u{201D}, \u{201C}Gym\u{201D}.")
    }

    /// L1: a colour taken at one spot is held, though it is the account copy's own default tint.
    /// "10 Parkway Dr" defaults green ("park"), "10 Pkwy Dr" pink: the guest copy's pink is a
    /// colour picked for it, and once the account's copy holds it the prompt doesn't come back.
    func testAColourTakenAtOneSpotIsHeldWhateverTheAccountsDefault() throws {
        let pinks = PlaceCategoryIcon.defaultColorHexes(for: "10 Pkwy Dr")
            .subtracting(PlaceCategoryIcon.defaultColorHexes(for: "10 Parkway Dr"))
        let pink = try XCTUnwrap(pinks.sorted().first)
        let full = "10 Parkway Dr, Springfield, IL 62701"
        let account = spot("10 Pkwy Dr", full)
        var guest = spot("10 Parkway Dr", full, 0.5)
        guest.colorHex = pink
        XCTAssertEqual(guest.customColorHex, pink, "picked for the guest copy")
        XCTAssertEqual(SyncCoordinator.conflicting([guest], favorites: [account]), [guest])
        let taken = FavoritesStore.takingDetails([account], from: [guest])
        XCTAssertEqual(taken.map(\.colorHex), [pink])
        XCTAssertEqual(taken.map(\.displayTitle), ["10 Parkway Dr"])
        XCTAssertNil(taken[0].customColorHex, "the premise: the account copy's own default")
        XCTAssertEqual(SyncCoordinator.kept(SyncSnapshot(favorites: [guest], recents: [], updatedAt: Date()),
                                            favorites: taken, recents: []).favorites, [guest], "held")
        XCTAssertTrue(SyncCoordinator.conflicting([guest], favorites: taken).isEmpty, "not offered again")
        XCTAssertEqual(FavoritesStore.takingDetails(taken, from: [guest]), taken, "a second time changes nothing")

        // The guest copy's own default isn't a colour anyone picked: not taken.
        var untouched = spot("10 Parkway Dr", full, 0.5)
        untouched.colorHex = try XCTUnwrap(PlaceCategoryIcon.defaultColorHexes(for: "10 Parkway Dr").sorted().first)
        XCTAssertNil(FavoritesStore.takingDetails([account], from: [untouched])[0].colorHex)
    }

    /// L2: a guest address skipped at one spot gives the account's copy the full address it
    /// lacks before coming off the guest list; without it, it isn't held.
    func testASkippedGuestAddressGivesItsFullAddress() {
        let full = "100 Main St, Springfield, IL 62701"
        let account = spot("100 Main St", nil)
        let guest = spot("100 Main St", full, 0.5)
        XCTAssertFalse(guest.isSameNamedPlace(as: account), "the premise: the strict rule fails")
        let offered = SyncSnapshot(favorites: [guest], recents: [], updatedAt: Date())
        XCTAssertTrue(SyncCoordinator.kept(offered, favorites: [account], recents: []).favorites.isEmpty,
                      "the account lacks its full address: not held")

        let merged = FavoritesStore.merging([account], with: [guest])
        XCTAssertEqual(merged.map(\.id), [account.id], "skipped")
        XCTAssertEqual(merged.map(\.address), [full], "its full address filled")
        XCTAssertEqual(SyncCoordinator.kept(offered, favorites: merged, recents: []).favorites, [guest])
        XCTAssertTrue(SyncCoordinator.conflicting([guest], favorites: merged).isEmpty)
        XCTAssertEqual(FavoritesStore.takingDetails([account], from: [guest]).map(\.address), [full], "and by the choice")

        // A second guest copy whose full address disagrees with the one filled is another building.
        let other = spot("100 Main Street", "100A Main St, Springfield, IL 62701", 0.3)
        XCTAssertEqual(FavoritesStore.merging([account], with: [guest, other]).map(\.id), [account.id, other.id])
    }

    /// Two guest copies at one spot under two names: "Use This Phone's Version" can't give the one
    /// account address both names. The first renames it and the second is added as its own, so
    /// both come off the guest list and neither is offered again, whatever runs twice.
    func testTwoGuestNamesAtOneSpotBothEndWithTheChoice() {
        let full = "100 Main St, Springfield, IL 62701"
        let account = spot("100 Main St", full)
        let first = spot("100 Main Street", full, 0.5)
        let second = spot("100 Main Str.", full, 0.8)
        let guest = [first, second]
        XCTAssertEqual(SyncCoordinator.conflicting(guest, favorites: [account]), guest)
        let taken = FavoritesStore.takingDetails([account], from: guest)
        XCTAssertEqual(taken.map(\.id), [account.id, second.id])
        XCTAssertEqual(taken.map(\.displayTitle), ["100 Main Street", "100 Main Str."])
        XCTAssertEqual(SyncCoordinator.kept(SyncSnapshot(favorites: guest, recents: [], updatedAt: Date()),
                                            favorites: taken, recents: []).favorites, guest)
        XCTAssertTrue(SyncCoordinator.conflicting(guest, favorites: taken).isEmpty)
        XCTAssertEqual(FavoritesStore.takingDetails(taken, from: guest), taken, "a second time changes nothing")
    }

    /// Signs in with `account` on this device and imports `guest` (no server), for the choices.
    @MainActor
    private func importing(_ guest: [FavoritePlace], into account: [FavoritePlace])
        -> (coordinator: SyncCoordinator, favorites: FavoritesStore, location: UserDataLocation, signOut: () -> Void) {
        let location = UserDataLocation(guest: MemoryKV(), accounts: MemoryKV())
        let favorites = FavoritesStore(location: location, scope: .guest, followsAccount: true)
        let recents = RecentSearchesStore(location: location, scope: .guest, followsAccount: true)
        favorites.applySynced(guest)
        let accountStore = AccountStore(store: MemoryKV())
        let coordinator = SyncCoordinator(favoritesStore: favorites, recentsStore: recents, accountStore: accountStore,
                                          backend: StubBackend(configured: false), baseDefaults: flags, location: location,
                                          clearWidget: {}, clearFeedback: { _ in })
        favorites.onChange = nil
        recents.onChange = nil
        let offered = UserDataVault.guestSnapshot(location: location)
        accountStore.signIn(Account(id: "55555555-aaaa-4bbb-8ccc-666666666666", provider: .apple))
        favorites.applySynced(account)
        coordinator.offerGuestImport(offered)
        coordinator.importGuestData()
        return (coordinator, favorites, location, { accountStore.signOut() })
    }

    /// Round 17 M1: a guest "102 Main St" seven metres from the account's "100 Main St" (whose
    /// full address is unknown) is skipped for it, but never gives it its full address under
    /// another name: not by the import, not by "Keep Account Version" or "Not Now". Only "Use
    /// This Phone's Version" does, with its name.
    @MainActor
    func testAPlainImportGivesNoNeighbourItsFullAddress() {
        let full = "102 Main St, Springfield, IL 62701"
        let a100 = spot("100 Main St", nil)
        let g102 = spot("102 Main St", full, 7)
        XCTAssertEqual(g102.sameSpotMatch(in: [a100]), a100, "the premise: the one candidate")
        let (merged, spots) = FavoritesStore.mergingRecordingSpots([a100], with: [g102])
        XCTAssertEqual(merged, [a100], "skipped, and the account's copy unchanged: no neighbour's address")
        XCTAssertEqual(spots, [g102.id: a100.id])
        XCTAssertEqual(SyncCoordinator.conflicting([g102], favorites: merged, spots: spots), [g102], "offered as a choice")
        let taken = FavoritesStore.takingDetails(merged, from: [g102], spots: spots)
        XCTAssertEqual(taken.map(\.address), [full], "the choice gives it")
        XCTAssertEqual(taken.map(\.displayTitle), ["102 Main St"])

        enum Choice: CaseIterable { case keepAccount, notNow, useGuest }
        for choice in Choice.allCases {
            let r = importing([g102], into: [a100])
            defer { r.signOut() }
            XCTAssertEqual(r.favorites.favorites, [a100], "\(choice): the import changes nothing")
            XCTAssertEqual(r.coordinator.pendingGuestConflict,
                           .init(favorites: [g102], accountNames: ["100 Main St"], spots: [g102.id: a100.id]))
            switch choice {
            case .keepAccount:
                r.coordinator.keepAccountVersion()
                XCTAssertEqual(r.favorites.favorites, [a100], "the account's copies don't change")
                XCTAssertTrue(UserDataVault.guestSnapshot(location: r.location).favorites.isEmpty)
            case .notNow:
                r.coordinator.declineGuestConflict()
                XCTAssertEqual(r.favorites.favorites, [a100])
                XCTAssertEqual(UserDataVault.guestSnapshot(location: r.location).favorites, [g102], "offered again")
            case .useGuest:
                r.coordinator.useGuestVersion()
                XCTAssertEqual(r.favorites.favorites.map(\.id), [a100.id])
                XCTAssertEqual(r.favorites.favorites.map(\.address), [full])
                XCTAssertEqual(r.favorites.favorites.map(\.displayTitle), ["102 Main St"])
                XCTAssertTrue(UserDataVault.guestSnapshot(location: r.location).favorites.isEmpty)
                XCTAssertNil(r.coordinator.pendingGuestConflict, "held now: not offered again")
            }
        }
    }

    /// Round 17 follow-up: one custom name over two streets is not the same name. The account's
    /// "100 Main St" and a guest "102 Main St" seven metres away, both shown as "Mom's": the plain
    /// import gives the account's copy no full address; "Use This Phone's Version" does.
    @MainActor
    func testASharedCustomNameGivesNoNeighbourItsFullAddress() {
        let full = "102 Main St, Springfield, IL 62701"
        var a100 = spot("100 Main St", nil)
        a100.customTitle = "Mom's"
        var g102 = spot("102 Main St", full, 7)
        g102.customTitle = "Mom's"
        XCTAssertEqual(a100.displayTitle, g102.displayTitle, "the premise: one shown name")
        XCTAssertEqual(g102.sameSpotMatch(in: [a100]), a100, "the premise: the one candidate")
        let (merged, spots) = FavoritesStore.mergingRecordingSpots([a100], with: [g102])
        XCTAssertEqual(merged, [a100], "skipped, and the account's copy unchanged")
        XCTAssertEqual(spots, [g102.id: a100.id])

        let r = importing([g102], into: [a100])
        defer { r.signOut() }
        XCTAssertEqual(r.favorites.favorites, [a100], "the import changes nothing")
        XCTAssertEqual(r.coordinator.pendingGuestConflict?.favorites, [g102], "offered as a choice")
        r.coordinator.useGuestVersion()
        XCTAssertEqual(r.favorites.favorites.map(\.id), [a100.id])
        XCTAssertEqual(r.favorites.favorites.map(\.address), [full], "the choice gives it")
        XCTAssertTrue(UserDataVault.guestSnapshot(location: r.location).favorites.isEmpty)
    }

    /// Round 17 L1: the account address a guest copy was skipped for is recorded at the import,
    /// so a guest Home the same import adds three metres away doesn't make it ambiguous after:
    /// "100 Main Street" is offered for "100 Main St" (not left to be added as a third favorite at
    /// the building next time), and "Use This Phone's Version" renames that one, never the Home.
    @MainActor
    func testTheImportsSpotMatchSurvivesWhatTheImportAdds() {
        let a100 = spot("100 Main St", nil)
        let street = spot("100 Main Street", nil, 0.5)
        var door = spot("98 Main St", nil, 3)
        door.customTitle = "Mom's door"
        door.role = .home
        let (merged, spots) = FavoritesStore.mergingRecordingSpots([a100], with: [street, door])
        XCTAssertEqual(merged.map(\.id), [a100.id, door.id], "the street skipped, the Home added")
        XCTAssertEqual(spots, [street.id: a100.id])
        XCTAssertNil(street.sameSpotMatch(in: merged), "the premise: resolved again, it is ambiguous")
        XCTAssertTrue(SyncCoordinator.conflicting([street, door], favorites: merged).isEmpty, "which offered nothing")

        let offered = SyncSnapshot(favorites: [street, door], recents: [], updatedAt: Date())
        XCTAssertEqual(SyncCoordinator.kept(offered, favorites: merged, recents: [], spots: spots).favorites, [door])
        XCTAssertEqual(SyncCoordinator.conflicting([street, door], favorites: merged, spots: spots), [street])
        XCTAssertEqual(SyncCoordinator.accountCopy(of: street, in: merged, spots: spots)?.id, a100.id)
        let taken = FavoritesStore.takingDetails(merged, from: [street], spots: spots)
        XCTAssertEqual(taken.map(\.displayTitle), ["100 Main Street", "Mom's door"], "the Home is untouched")
        XCTAssertEqual(SyncCoordinator.kept(offered, favorites: taken, recents: [], spots: spots).favorites, [street, door])
        XCTAssertNil(SyncCoordinator.accountCopy(of: street, in: [door], spots: spots),
                     "a recorded match the account no longer holds is none, never another favorite")

        let r = importing([street, door], into: [a100])
        defer { r.signOut() }
        XCTAssertEqual(r.coordinator.pendingGuestConflict,
                       .init(favorites: [street], accountNames: ["100 Main St"], spots: [street.id: a100.id]))
        XCTAssertEqual(UserDataVault.guestSnapshot(location: r.location).favorites, [street], "the Home came off")
        r.coordinator.useGuestVersion()
        XCTAssertEqual(r.favorites.favorites.map(\.displayTitle), ["100 Main Street", "Mom's door"])
        XCTAssertEqual(r.favorites.favorites.map(\.id), [a100.id, door.id], "nothing added")
        XCTAssertTrue(UserDataVault.guestSnapshot(location: r.location).favorites.isEmpty)
    }

    /// Round 17 L3: the prompt names at most three favorites, then how many more.
    @MainActor
    func testTheConflictPromptNamesAtMostThree() {
        let guests = (1...5).map { spot("\($0) Main Street", nil, Double($0)) }
        let names = (1...5).map { "\($0) Main St" }
        func message(_ count: Int) -> String {
            ProfileSheet.guestConflictMessage(.init(favorites: Array(guests.prefix(count)),
                                                    accountNames: Array(names.prefix(count)), spots: [:]))
        }
        func pair(_ n: Int) -> String { "\u{201C}\(n) Main Street\u{201D} as \u{201C}\(n) Main St\u{201D}" }
        XCTAssertEqual(message(3), "3 favorites are already in your account under another name: \(pair(1)), \(pair(2)), \(pair(3)).")
        XCTAssertEqual(message(4), "4 favorites are already in your account under another name: \(pair(1)), \(pair(2)), \(pair(3)), and 1 more.")
        XCTAssertEqual(message(5), "5 favorites are already in your account under another name: \(pair(1)), \(pair(2)), \(pair(3)), and 2 more.")
    }

    /// Next-door places with different names (50 m apart) are two places; within 100 m only the
    /// same name is the same place.
    func testNeighboursAreTwoPlacesButTheSameNameNearbyIsOne() {
        let shop = place("Bookshop", "Books", 40.75000, -73.98000)
        let neighbour = place("Bakery", "Bread", 40.75045, -73.98000)
        XCTAssertFalse(shop.isSamePlace(as: neighbour))
        XCTAssertEqual(FavoritesStore.merging([shop], with: [neighbour]).count, 2)
        let shopAgain = place("Bookshop", "Books", 40.75045, -73.98000)
        XCTAssertTrue(shop.isSamePlace(as: shopAgain), "a geocoder's jitter of 50 m on the same name is one place")
        XCTAssertFalse(place("Bookshop", "Books", 40.75200, -73.98000).isSamePlace(as: shop), "200 m away is another place")
    }

    /// Without a position on either, the name and subtitle decide; an address and a place never match.
    func testWithoutAPositionTheNameDecides() {
        let a = place("Library", "Main St", 0, 0)
        XCTAssertTrue(a.isSamePlace(as: place("Library", "Main St", 0, 0)))
        // One with a position and one without: the strict rule needs a position on both or neither,
        // or an unplaced copy could join two branches far apart.
        XCTAssertFalse(a.isSamePlace(as: place("Library", "Main St", 40.7, -73.9)))
        XCTAssertFalse(a.isSamePlace(as: place("Library", "Oak St", 0, 0)))
        XCTAssertFalse(place("Library", "Main St", .nan, -73.9).identity.hasCoordinate)
        let building = address("1 Main St", "1 Main St, Town", 40.75, -73.98)
        let shop = place("1 Main St", "", 40.75, -73.98)
        XCTAssertFalse(building.isSamePlace(as: shop))
    }

    /// The exact place, or the same place by the strict rule (the import skipped it), clears a
    /// guest copy: same name, subtitle, kind and address within 100 m.
    func testKeptTakesTheSamePlaceByTheStrictRule() {
        let guestCopy = place("Gym", "Gym St", 40.70, -73.90)
        let sameUnderAnotherID = place("Gym", "Gym St", 40.70, -73.90)
        let moved = place("Gym", "Gym St", 40.7002, -73.90)
        let offered = SyncSnapshot(favorites: [guestCopy], recents: [], updatedAt: Date())
        XCTAssertEqual(SyncCoordinator.kept(offered, favorites: [sameUnderAnotherID], recents: []).favorites, [guestCopy])
        XCTAssertTrue(moved.isSamePlace(as: guestCopy))
        XCTAssertEqual(SyncCoordinator.kept(offered, favorites: [moved], recents: []).favorites, [guestCopy],
                       "22 m off is the same place by the strict rule: the import skipped it, so it comes off")
        XCTAssertTrue(SyncCoordinator.kept(offered, favorites: [place("Gym", "Oak St", 40.70, -73.90)], recents: [])
            .favorites.isEmpty, "another subtitle is another place: it stays")
    }

    func testKeptIsWhatTheAccountHolds() {
        let a = favorite("A"), b = favorite("B")
        let r1 = recent("R1", minutesAgo: 1), r2 = recent("R2", minutesAgo: 2)
        let sameDifferentID = favorite("B")
        let kept = SyncCoordinator.kept(SyncSnapshot(favorites: [a, b], recents: [r1, r2], updatedAt: Date()),
                                        favorites: [sameDifferentID], recents: [r1])
        XCTAssertEqual(kept.favorites, [b], "the same place under another id counts as kept")
        XCTAssertEqual(kept.recents, [r1])
    }

    /// A sync merge dedupes by place (`isSameSavedPlace`), like the import: two "Walmart, Orlando"
    /// 5 km apart, which a guest import kept apart, both survive a sync.
    func testSyncKeepsSameNamedBranchesApart() {
        let west = place("Walmart", "Orlando", 28.5383, -81.4300)
        let east = place("Walmart", "Orlando", 28.5383, -81.3790)  // ~5 km east
        XCTAssertFalse(west.isSamePlace(as: east))
        let merged = SyncSnapshot.merged(local: SyncSnapshot(favorites: [west], recents: [], updatedAt: Date()),
                                         remote: SyncSnapshot(favorites: [east], recents: [], updatedAt: Date()),
                                         base: .empty)
        XCTAssertEqual(merged.favorites.map(\.id), [west.id, east.id])
        // Both on one device too (as the import leaves them): a sync with the server keeps both.
        let both = SyncSnapshot(favorites: [west, east], recents: [], updatedAt: Date())
        XCTAssertEqual(SyncSnapshot.merged(local: both, remote: .empty, base: .empty).favorites.map(\.id), [west.id, east.id])

        let rWest = RecentSearch(id: UUID(), title: "Walmart", subtitle: "Orlando", latitude: 28.5383, longitude: -81.4300, date: Date())
        let rEast = RecentSearch(id: UUID(), title: "Walmart", subtitle: "Orlando", latitude: 28.5383, longitude: -81.3790,
                                 date: Date().addingTimeInterval(-60))
        let recents = SyncSnapshot.merged(local: SyncSnapshot(favorites: [], recents: [rWest], updatedAt: Date()),
                                          remote: SyncSnapshot(favorites: [], recents: [rEast], updatedAt: Date()),
                                          base: .empty).recents
        XCTAssertEqual(recents.map(\.id), [rWest.id, rEast.id])
    }

    /// A sync never takes two names for one place, however close: a dentist and a bank sharing
    /// one coordinate are both kept (a drop there would spread to every device). The same name
    /// with a geocoder's jitter is still one, the first kept (this device's; the newest recent).
    func testSyncKeepsTwoNamesAtOneSpotAndMergesTheSameName() {
        let dentist = place("Smile Dental", "Suite 200", 40.75360, -73.98380)
        let bank = place("First Bank", "Ground floor", 40.75360, -73.98380)
        XCTAssertFalse(dentist.isSamePlace(as: bank), "not even the guest-import skip takes two businesses for one")
        XCTAssertFalse(dentist.isSameNamedPlace(as: bank))
        let merged = SyncSnapshot.merged(local: SyncSnapshot(favorites: [dentist], recents: [], updatedAt: Date()),
                                         remote: SyncSnapshot(favorites: [bank], recents: [], updatedAt: Date()),
                                         base: .empty)
        XCTAssertEqual(merged.favorites.map(\.id), [dentist.id, bank.id])
        let jitter = place("Smile Dental", "Suite 200", 40.75400, -73.98380)  // ~45 m
        XCTAssertEqual(SyncSnapshot.merged(local: SyncSnapshot(favorites: [dentist], recents: [], updatedAt: Date()),
                                           remote: SyncSnapshot(favorites: [jitter], recents: [], updatedAt: Date()),
                                           base: .empty).favorites.map(\.id), [dentist.id])

        let older = RecentSearch(id: UUID(), title: "Bryant Park", subtitle: "New York, NY", latitude: 40.75360, longitude: -73.98380,
                                 date: Date().addingTimeInterval(-600))
        let renamed = RecentSearch(id: UUID(), title: "Bryant Park Grill", subtitle: "25 W 40th St", latitude: 40.75362,
                                   longitude: -73.98381, date: Date())
        let newer = RecentSearch(id: UUID(), title: "Bryant Park", subtitle: "New York, NY", latitude: 40.75380,
                                 longitude: -73.98380, date: Date().addingTimeInterval(-60))
        let recents = SyncSnapshot.merged(local: SyncSnapshot(favorites: [], recents: [older], updatedAt: Date()),
                                          remote: SyncSnapshot(favorites: [], recents: [renamed, newer], updatedAt: Date()),
                                          base: .empty).recents
        XCTAssertEqual(recents.map(\.id), [renamed.id, newer.id], "two names: two recents; the same name: the newest")
    }

    /// The first sync after an upgrade, through the coordinator: two favorites under different
    /// names at one coordinate, on this device and already on the server, are both kept here and
    /// both pushed.
    @MainActor
    func testTwoNamesAtOneSpotSurviveTheMergeAndThePush() async throws {
        let backend = StubBackend()
        let dentist = place("Smile Dental", "Suite 200", 40.75360, -73.98380)
        var bank = place("First Bank", "Ground floor", 40.75360, -73.98380)
        bank.role = .work
        let cafe = place("Corner Café", "Lobby", 40.75360, -73.98380)
        backend.server = SyncSnapshot(favorites: [dentist, bank, cafe], recents: [], updatedAt: Date())
        backend.revision = 1
        let (coordinator, favorites, _, _) = signedIn(backend: backend, places: [dentist, bank])
        await settle(coordinator)
        let ids = [dentist.id, bank.id, cafe.id]
        XCTAssertEqual(favorites.favorites.map(\.id), ids)
        XCTAssertEqual(favorites.favorite(with: .work)?.id, bank.id, "Work stays on the bank")
        XCTAssertEqual(backend.server.favorites.map(\.id), ids)
        XCTAssertTrue(backend.pushed.allSatisfy { Set($0.favorites.map(\.id)) == Set(ids) }, "no push dropped one")
    }

    /// Both imports skip only the same name for a business: another name at one spot is added, not
    /// lost (the legacy list is deleted after its import) and not left behind (a guest copy the
    /// import skipped would stay on the guest list and be offered at every sign-in).
    func testTheImportsSkipOnlyTheSameName() {
        let dentist = place("Smile Dental", "Suite 200", 40.75360, -73.98380)
        let bank = place("First Bank", "Ground floor", 40.75360, -73.98380)
        XCTAssertEqual(FavoritesStore.merging([dentist], with: [bank]).map(\.id), [dentist.id, bank.id], "a guest import adds it")
        XCTAssertEqual(FavoritesStore.merging([dentist], with: [bank], skippingNearby: false).map(\.id), [dentist.id, bank.id])
        let again = place("Smile Dental", "Suite 200", 40.75361, -73.98380)
        XCTAssertEqual(FavoritesStore.merging([dentist], with: [again], skippingNearby: false).map(\.id), [dentist.id])
        let r1 = RecentSearch(id: UUID(), title: "Smile Dental", subtitle: "Suite 200", latitude: 40.75360, longitude: -73.98380, date: Date())
        let r2 = RecentSearch(id: UUID(), title: "First Bank", subtitle: "Ground floor", latitude: 40.75360, longitude: -73.98380,
                              date: Date().addingTimeInterval(-60))
        XCTAssertEqual(RecentSearchesStore.merging([r1], with: [r2]).map(\.id), [r1.id, r2.id])
        // Recents skip nothing beyond the same place by the strict rule, for either import.
        // The account's own recents are never dropped for another name, even by a newer guest one.
        let guestNewer = RecentSearch(id: UUID(), title: "First Bank", subtitle: "Ground floor", latitude: 40.75360,
                                      longitude: -73.98380, date: Date().addingTimeInterval(60))
        XCTAssertTrue(RecentSearchesStore.merging([r1], with: [guestNewer]).contains { $0.id == r1.id })
    }

    /// A skipped same-name copy's Home or Work isn't lost: it moves to the account's copy when
    /// that one has none and the account lacks the role; a role the account holds stays put.
    func testTheLegacyImportCarriesASkippedCopysRole() throws {
        let dentist = place("Smile Dental", "Suite 200", 40.75360, -73.98380)
        var legacyDentist = place("Smile Dental", "Suite 200", 40.75361, -73.98380)
        legacyDentist.role = .work
        let carried = FavoritesStore.merging([dentist], with: [legacyDentist], skippingNearby: false)
        XCTAssertEqual(carried.map(\.id), [dentist.id], "still skipped")
        XCTAssertEqual(carried.first?.role, .work, "its Work moved to the account's copy")
        XCTAssertEqual(FavoritesStore.merging([dentist], with: [legacyDentist]).first?.role, .work, "a guest import too")
        // The account already has a Work elsewhere: it stays there, nothing doubles.
        var office = place("Office", "HQ", 40.70000, -74.00000)
        office.role = .work
        let held = FavoritesStore.merging([dentist, office], with: [legacyDentist], skippingNearby: false)
        XCTAssertEqual(held.map(\.id), [dentist.id, office.id])
        XCTAssertEqual(held.filter { $0.role == .work }.map(\.id), [office.id])
        // The account's copy holds Home: the legacy copy's Work is kept on it, added rather than lost.
        var homeDentist = dentist
        homeDentist.role = .home
        let both = FavoritesStore.merging([homeDentist], with: [legacyDentist], skippingNearby: false)
        XCTAssertEqual(both.map(\.id), [dentist.id, legacyDentist.id])
        XCTAssertEqual(both.map(\.role), [.home, .work])
        // The same id carries its role the same way.
        var sameID = dentist
        sameID.role = .home
        let byID = FavoritesStore.merging([dentist], with: [sameID], skippingNearby: false)
        XCTAssertEqual(byID.map(\.id), [dentist.id])
        XCTAssertEqual(byID.first?.role, .home)
        let store = FavoritesStore(store: MemoryKV())
        store.applySynced([dentist])
        store.importFavorites([legacyDentist], skippingNearby: false)
        XCTAssertEqual(store.favorite(with: .work)?.id, dentist.id, "the store saves the carried role")
    }

    /// A search result's star, from where the result is.
    private func result(_ title: String, _ latitude: Double, _ longitude: Double) -> SearchResult {
        let item = MKMapItem(location: CLLocation(latitude: latitude, longitude: longitude), address: nil)
        item.name = title
        return SearchResult(mapItem: item)
    }

    /// `result` as the star saves it.
    private func saved(_ title: String, _ latitude: Double, _ longitude: Double) -> FavoritePlace {
        let r = result(title, latitude, longitude)
        return FavoritePlace(id: UUID(), title: r.title, subtitle: r.subtitle, latitude: latitude, longitude: longitude)
    }

    /// Another branch with the same name isn't this result's favourite, and its star removes only
    /// the branch it matched.
    func testTheStarIsTheResultsOwnBranch() throws {
        let store = FavoritesStore(store: MemoryKV())
        let west = result("Walmart", 28.5383, -81.4300)
        let east = result("Walmart", 28.5383, -81.3790)
        store.toggle(west)
        XCTAssertTrue(store.isFavorite(west))
        XCTAssertFalse(store.isFavorite(east), "the branch 5 km away isn't saved")
        store.toggle(east)
        XCTAssertEqual(store.favorites.count, 2, "saving the other branch didn't unsave the first")
        let westID = try XCTUnwrap(store.favorite(matching: west)?.id)
        let eastID = try XCTUnwrap(store.favorite(matching: east)?.id)
        XCTAssertNotEqual(westID, eastID)
        store.toggle(east)
        XCTAssertEqual(store.favorites.map(\.id), [westID], "unsaving the east branch left the west one")
        XCTAssertTrue(store.isFavorite(west))
        XCTAssertFalse(store.isFavorite(east))
    }

    /// Next door under another name is another place: "Chase" 6 m from a saved "Starbucks"
    /// shows unsaved, and saving it keeps Starbucks.
    func testANeighbourUnderAnotherNameIsNotTheFavorite() throws {
        let store = FavoritesStore(store: MemoryKV())
        let starbucks = result("Starbucks", 28.53830, -81.43000)
        let chase = result("Chase", 28.53835, -81.43000)  // ~6 m north
        store.toggle(starbucks)
        XCTAssertTrue(store.isFavorite(starbucks))
        XCTAssertFalse(store.isFavorite(chase))
        store.toggle(chase)
        XCTAssertEqual(store.favorites.map(\.title), ["Starbucks", "Chase"], "saving Chase kept Starbucks")
        let chaseID = try XCTUnwrap(store.favorite(matching: chase)?.id)
        XCTAssertEqual(store.favorite(matching: starbucks)?.title, "Starbucks")
        store.toggle(chase)
        XCTAssertFalse(store.favorites.contains { $0.id == chaseID }, "unsaving Chase removed only Chase")
        XCTAssertEqual(store.favorites.map(\.title), ["Starbucks"])
        // 50 m off under another name is a neighbour too.
        XCTAssertFalse(store.isFavorite(result("Starbucks Reserve", 28.53875, -81.43000)))
    }

    /// The best candidate, not the first: the same name 28 m off beats another name 5 m off (or
    /// even at the very spot), and of two with the same name the nearer wins.
    func testTheStarPicksTheBestCandidate() throws {
        let store = FavoritesStore(store: MemoryKV())
        let target = result("Blue Bottle", 28.53830, -81.43000)
        store.applySynced([
            saved("Pharmacy", 28.53834, -81.43000),      // ~5 m, another name
            saved("Blue Bottle", 28.53855, -81.43000),   // ~28 m, the same name (a tap's 30 m reach)
        ])
        XCTAssertEqual(store.favorite(matching: target)?.title, "Blue Bottle")
        let exactSpotOtherName = saved("Blue Bottle Coffee", 28.53830, -81.43000)  // 0 m, another name
        let nearerSameName = saved("Blue Bottle", 28.53840, -81.43000)           // ~11 m, the same name
        store.applySynced(store.favorites + [exactSpotOtherName, nearerSameName])
        XCTAssertEqual(store.favorite(matching: target)?.id, nearerSameName.id, "the nearest of the same name")
        store.toggle(target)
        XCTAssertFalse(store.favorites.contains { $0.id == nearerSameName.id })
        XCTAssertEqual(store.favorites.count, 3, "the toggle removed only the matched id")
        // Only another name left within reach: a business under another name never matches,
        // even at the very spot.
        store.applySynced([exactSpotOtherName])
        XCTAssertNil(store.favorite(matching: target))
    }

    /// A dentist and a bank at one spot (0 m) are two places: the bank shows unsaved, saving it
    /// keeps the dentist and its Work, and unsaving the dentist leaves the bank.
    func testABankAtTheDentistsSpotIsAnotherPlace() throws {
        let store = FavoritesStore(store: MemoryKV())
        let dentist = result("Smile Dental", 40.75360, -73.98380)
        let bank = result("Chase Bank", 40.75360, -73.98380)
        store.toggle(dentist)
        let dentistID = try XCTUnwrap(store.favorite(matching: dentist)?.id)
        store.setRole(.work, for: store.favorites[0])
        XCTAssertFalse(store.isFavorite(bank), "the bank shows unsaved")
        XCTAssertNil(store.favorite(matching: bank))
        store.toggle(bank)
        XCTAssertEqual(store.favorites.map(\.title), ["Smile Dental", "Chase Bank"], "saving the bank kept the dentist")
        XCTAssertEqual(store.favorite(with: .work)?.id, dentistID, "the dentist kept Work")
        XCTAssertEqual(store.favorite(matching: dentist)?.id, dentistID)
        let bankID = try XCTUnwrap(store.favorite(matching: bank)?.id)
        XCTAssertNotEqual(bankID, dentistID)
        store.toggle(dentist)
        XCTAssertEqual(store.favorites.map(\.id), [bankID], "unsaving the dentist left the bank")
        XCTAssertNil(store.favorite(with: .work))
    }

    /// A same-named favorite without a position doesn't outrank a positioned one: its distance is
    /// unknown, not zero.
    func testASameNamedFavoriteWithoutAPositionRanksLast() {
        let store = FavoritesStore(store: MemoryKV())
        let target = result("Blue Bottle", 28.53830, -81.43000)
        let template = saved("Blue Bottle", 28.53830, -81.43000)
        let unplaced = FavoritePlace(id: UUID(), title: template.title, subtitle: template.subtitle, latitude: 0, longitude: 0)
        let nearby = saved("Blue Bottle", 28.53855, -81.43000)  // ~28 m, within a tap's 30 m reach
        store.applySynced([unplaced, nearby])
        XCTAssertEqual(store.favorite(matching: target)?.id, nearby.id, "the positioned one wins")
        store.applySynced([nearby, unplaced])
        XCTAssertEqual(store.favorite(matching: target)?.id, nearby.id, "whatever the order")
        store.applySynced([unplaced])
        XCTAssertEqual(store.favorite(matching: target)?.id, unplaced.id, "alone, it still matches")
        let known = PlaceIdentity.StarMatch(sameName: true, distance: 90)
        let unknown = PlaceIdentity.StarMatch(sameName: true, distance: nil)
        XCTAssertLessThan(known, unknown)
        XCTAssertFalse(unknown < known)
        XCTAssertLessThan(unknown, PlaceIdentity.StarMatch(sameName: false, distance: 0), "the same name still ranks first")
    }

    /// An address the geocoder wrote another way at the same building is the saved address; a
    /// house next door (another full address) isn't.
    func testARenamedAddressIsTheFavoriteButNextDoorIsNot() {
        let saved = address("100 Main St", "100 Main St, Springfield, NJ", 40.75000, -73.98000)
        let renamed = PlaceIdentity(title: "100 Main Street", subtitle: "", isAddress: true, address: "100 Main St, Springfield, NJ",
                                    latitude: 40.75004, longitude: -73.98000)  // ~4 m
        let nextDoor = PlaceIdentity(title: "102 Main St", subtitle: "", isAddress: true, address: "102 Main St, Springfield, NJ",
                                     latitude: 40.75004, longitude: -73.98000)
        XCTAssertNotNil(saved.identity.starMatch(for: renamed))
        XCTAssertNil(saved.identity.starMatch(for: nextDoor))
        XCTAssertNil(saved.identity.starMatch(for: PlaceIdentity(title: "100 Main St", subtitle: "", isAddress: false, address: nil,
                                                                 latitude: 40.75, longitude: -73.98)), "a business is never an address")
    }

    /// The identity contract: an address and a business are never the same place, even at one
    /// spot; between 10 m and 100 m two places match only with the same title and subtitle.
    func testIdentityContract() {
        let building = address("1 Main St", "1 Main St, Town", 40.75, -73.98)
        XCTAssertFalse(building.isSamePlace(as: place("1 Main St", "", 40.75, -73.98)))
        XCTAssertFalse(place("1 Main St", "", 40.75, -73.98).identity.isSameSavedPlace(as: building.identity))
        let shop = place("Bookshop", "Books", 40.75000, -73.98000)
        XCTAssertTrue(shop.isSamePlace(as: place("Bookshop", "Books", 40.75045, -73.98000)), "50 m, same title and subtitle")
        XCTAssertFalse(shop.isSamePlace(as: place("Bookshop", "Rare books", 40.75045, -73.98000)), "50 m, another subtitle")
        XCTAssertFalse(shop.isSamePlace(as: place("Book Shop", "Books", 40.75045, -73.98000)), "50 m, another title")
        XCTAssertFalse(shop.isSamePlace(as: place("Book Shop", "Rare books", 40.75005, -73.98000)),
                       "6 m under another name: two businesses, even for the guest import")
        let renamed = address("1 Main Street", "1 Main St, Town", 40.75005, -73.98)
        XCTAssertTrue(building.isSamePlace(as: renamed), "6 m: one building the geocoder renamed")
        XCTAssertFalse(building.isSamePlace(as: address("1 Main Street", "3 Oak Ave, Town", 40.75005, -73.98)),
                       "6 m, but the full addresses disagree")
    }

    /// A guest copy comes off when the account holds the same place by the strict rule, whatever
    /// its details (the import gave the account's copy any it lacked); the same id alone isn't
    /// enough, when the place under it isn't the same.
    func testKeptNeedsTheSamePlaceNotJustTheID() {
        var guestCopy = place("Gym", "Gym St", 40.70, -73.90)
        guestCopy.role = .work
        let offered = SyncSnapshot(favorites: [guestCopy], recents: [], updatedAt: Date())
        var renamed = guestCopy
        renamed.customTitle = "Workouts"
        XCTAssertEqual(SyncCoordinator.kept(offered, favorites: [renamed], recents: []).favorites, [guestCopy],
                       "renamed on the account: still this place")
        var recoloured = guestCopy
        recoloured.colorHex = "#FF0000"
        XCTAssertEqual(SyncCoordinator.kept(offered, favorites: [recoloured], recents: []).favorites, [guestCopy],
                       "recoloured on the account: still this place")
        let moved = FavoritePlace(id: guestCopy.id, title: "Gym", subtitle: "Gym St", latitude: 40.7020, longitude: -73.90)
        XCTAssertTrue(SyncCoordinator.kept(offered, favorites: [moved], recents: []).favorites.isEmpty,
                      "same id, but 220 m off: not this place, it stays")
        var roleDropped = guestCopy
        roleDropped.role = nil
        XCTAssertEqual(SyncCoordinator.kept(offered, favorites: [roleDropped], recents: []).favorites, [guestCopy],
                       "the import drops a role the account has: still this favourite")

        let r = RecentSearch(id: UUID(), title: "Gym", subtitle: "Gym St", latitude: 40.70, longitude: -73.90, date: Date())
        let rMoved = RecentSearch(id: r.id, title: "Gym", subtitle: "Gym St", latitude: 40.7020, longitude: -73.90, date: Date())
        XCTAssertTrue(SyncCoordinator.kept(SyncSnapshot(favorites: [], recents: [r], updatedAt: Date()), favorites: [], recents: [rMoved])
            .recents.isEmpty)
    }

    /// A guest copy the strict rule matched comes off only when the account's copy carries every
    /// detail the guest copy has: its own name, emoji or colour, conflicting with the account's,
    /// keeps it on the guest list ("Mom's coffee" isn't lost to the account's "Work coffee").
    func testKeptLeavesAGuestCopyWhoseOwnDetailsConflict() {
        var guestCopy = place("Joe's Coffee", "Coffee shop", 40.70, -73.90)
        guestCopy.customTitle = "Mom's coffee"
        var account = place("Joe's Coffee", "Coffee shop", 40.7002, -73.90)
        account.customTitle = "Work coffee"
        let offered = SyncSnapshot(favorites: [guestCopy], recents: [], updatedAt: Date())
        XCTAssertTrue(SyncCoordinator.kept(offered, favorites: [account], recents: []).favorites.isEmpty,
                      "another name on the account's copy: the guest's stays")
        // Through the import: the account's name wins, so the guest copy must stay.
        let store = FavoritesStore(store: MemoryKV())
        store.applySynced([account])
        store.importFavorites([guestCopy])
        XCTAssertEqual(store.favorites.map(\.customTitle), ["Work coffee"])
        XCTAssertTrue(SyncCoordinator.kept(offered, favorites: store.favorites, recents: []).favorites.isEmpty)

        var emojiGuest = place("Joe's Coffee", "Coffee shop", 40.70, -73.90)
        emojiGuest.emoji = "☕️"
        var emojiAccount = account
        emojiAccount.customTitle = nil
        emojiAccount.emoji = "🍩"
        XCTAssertTrue(SyncCoordinator.kept(SyncSnapshot(favorites: [emojiGuest], recents: [], updatedAt: Date()),
                                           favorites: [emojiAccount], recents: []).favorites.isEmpty, "another emoji: stays")
        var colourGuest = emojiGuest
        colourGuest.emoji = nil
        colourGuest.colorHex = "#00FF00"
        var colourAccount = emojiAccount
        colourAccount.colorHex = "#FF0000"
        XCTAssertTrue(SyncCoordinator.kept(SyncSnapshot(favorites: [colourGuest], recents: [], updatedAt: Date()),
                                           favorites: [colourAccount], recents: []).favorites.isEmpty, "another colour: stays")

        // Details the import gave the account's copy, or the same ones: the guest copy comes off.
        let plain = place("Joe's Coffee", "Coffee shop", 40.7002, -73.90)
        let filled = FavoritesStore.merging([plain], with: [guestCopy])
        XCTAssertEqual(filled.map(\.customTitle), ["Mom's coffee"])
        XCTAssertEqual(SyncCoordinator.kept(offered, favorites: filled, recents: []).favorites, [guestCopy])
        var sameName = account
        sameName.customTitle = "Mom's coffee"
        sameName.emoji = "🍩"
        XCTAssertEqual(SyncCoordinator.kept(offered, favorites: [sameName], recents: []).favorites, [guestCopy],
                       "the same name, and an emoji only the account has")
        var emptyName = guestCopy
        emptyName.customTitle = ""
        XCTAssertEqual(SyncCoordinator.kept(SyncSnapshot(favorites: [emptyName], recents: [], updatedAt: Date()),
                                            favorites: [account], recents: []).favorites, [emptyName],
                       "an empty name is no detail")
    }

    /// A colour that is only the title's default tint is no colour of its own. A system default
    /// (`.brown` for a coffee shop) resolves to another hex in dark mode, so the edit sheet used
    /// to save one hex in light mode and another in dark: the guest and account copies conflicted
    /// over a colour nobody picked, and the import offer came back at every sign-in.
    func testADefaultTintIsNoColourOfItsOwn() {
        func brown(_ style: UIUserInterfaceStyle, _ contrast: UIAccessibilityContrast = .normal) -> String {
            UIColor.systemBrown.resolvedColor(with: UITraitCollection(traitsFrom: [
                UITraitCollection(userInterfaceStyle: style),
                UITraitCollection(accessibilityContrast: contrast),
            ])).hexString
        }
        let defaults = PlaceCategoryIcon.defaultColorHexes(for: "Joe's Coffee")
        let (light, dark) = (brown(.light), brown(.dark))
        XCTAssertEqual(defaults, [light, dark, brown(.light, .high), brown(.dark, .high)],
                       "brown in light and dark mode, each at normal and Increase Contrast")
        XCTAssertEqual(defaults.count, 4)
        for hex in defaults {
            var saved = place("Joe's Coffee", "Coffee shop", 40.70, -73.90)
            saved.colorHex = hex
            XCTAssertNil(saved.customColorHex, "\(hex), saved with Increase Contrast on or off, is no colour of its own")
        }
        var guestCopy = place("Joe's Coffee", "Coffee shop", 40.70, -73.90)
        guestCopy.colorHex = light
        var account = place("Joe's Coffee", "Coffee shop", 40.7002, -73.90)
        account.colorHex = dark
        XCTAssertNil(guestCopy.customColorHex)
        XCTAssertNil(account.customColorHex)
        XCTAssertTrue(account.holdsDetails(of: guestCopy), "light and dark default: no conflict")
        let offered = SyncSnapshot(favorites: [guestCopy], recents: [], updatedAt: Date())
        XCTAssertEqual(SyncCoordinator.kept(offered, favorites: [account], recents: []).favorites, [guestCopy],
                       "existing data stops looping: the guest copy comes off")
        XCTAssertTrue(SyncCoordinator.conflicting([guestCopy], favorites: [account]).isEmpty)
        var lowercase = guestCopy
        lowercase.colorHex = dark.lowercased()
        XCTAssertNil(lowercase.customColorHex, "a hex written in lowercase is the same default")
        var noColour = account
        noColour.colorHex = nil
        XCTAssertTrue(noColour.holdsDetails(of: guestCopy), "a default against none: no conflict")
        XCTAssertNil(noColour.fillingDetails(from: guestCopy).colorHex, "a default isn't given to the kept copy")

        // A colour someone picked still counts, against a default or another colour.
        var picked = guestCopy
        picked.colorHex = "#00FF00"
        XCTAssertEqual(picked.customColorHex, "#00FF00")
        XCTAssertFalse(account.holdsDetails(of: picked))
        XCTAssertEqual(noColour.fillingDetails(from: picked).colorHex, "#00FF00")
        // Another title's default is a real colour here: brown is no default for a gym.
        var gym = place("Gym", "Oak St", 40.70, -73.90)
        gym.colorHex = light
        XCTAssertEqual(gym.customColorHex, light)
    }

    /// The edit sheet saves exactly the colour picked, even one that is a title's default (a
    /// Work favorite drawn blue, recoloured the brown its name would give it, stays brown), and
    /// with the picker untouched keeps whatever the favorite had, unchanged: an old saved default
    /// isn't cleared, or a Work favorite drawn brown would turn blue. Only the sync merge reads a
    /// default as no colour (`customColorHex`).
    func testTheEditSheetSavesThePickedColourExactly() {
        let plain = place("Joe's Coffee", "Coffee shop", 40.70, -73.90)
        XCTAssertNil(EditFavoriteSheet.savedColorHex(picked: nil, favorite: plain), "untouched: still none")
        for hex in PlaceCategoryIcon.defaultColorHexes(for: "Joe's Coffee") {
            XCTAssertEqual(EditFavoriteSheet.savedColorHex(picked: hex, favorite: plain), hex, "a default picked is still picked")
        }
        XCTAssertEqual(EditFavoriteSheet.savedColorHex(picked: "#00FF00", favorite: plain), "#00FF00")
        var coloured = plain
        coloured.colorHex = "#123456"
        XCTAssertEqual(EditFavoriteSheet.savedColorHex(picked: nil, favorite: coloured), "#123456",
                       "untouched keeps the colour it had, not the picker's round trip")
        var work = plain
        work.role = .work
        work.colorHex = PlaceCategoryIcon.defaultColorHexes(for: "Joe's Coffee").first
        XCTAssertEqual(EditFavoriteSheet.savedColorHex(picked: nil, favorite: work), work.colorHex,
                       "an untouched Work favorite drawn brown stays brown")
    }

    /// The edit sheet opens on the colour the favorite is drawn in: its own, else blue for Home
    /// and Work, else the default for the name it's shown under.
    func testAFavoriteIsDrawnAndEditedInOneTint() {
        var cafe = place("Joe's Coffee", "Coffee shop", 40.70, -73.90)
        XCTAssertEqual(cafe.tint, .brown)
        cafe.customTitle = "Gym"
        XCTAssertEqual(cafe.tint, .pink, "the shown name's default")
        XCTAssertEqual(cafe.defaultSymbol, "figure.run")
        cafe.role = .work
        XCTAssertEqual(cafe.tint, .blue, "Home and Work are blue")
        XCTAssertEqual(cafe.defaultSymbol, FavoritePlace.Role.work.symbol)
        cafe.colorHex = "#00FF00"
        XCTAssertEqual(cafe.tint, Color(hex: "#00FF00"), "a colour of its own wins")
    }

    /// A guest copy whose own name conflicts with the account's is offered as a choice
    /// (`SyncCoordinator.conflicting`), and either choice ends it: keeping the account's version
    /// takes the guest copy off, and using the guest's gives the account's copy its details
    /// (`FavoritesStore.takingDetails`), after which `kept` takes it off.
    func testAConflictingGuestCopyCanTakeEitherVersion() {
        var guestCopy = place("Joe's Coffee", "Coffee shop", 40.70, -73.90)
        guestCopy.customTitle = "Mom's coffee"
        guestCopy.emoji = "☕️"
        var account = place("Joe's Coffee", "Coffee shop", 40.7002, -73.90)
        account.customTitle = "Work coffee"
        account.emoji = "🍩"
        account.colorHex = "#FF0000"
        account.role = .work
        let other = place("Gym", "Oak St", 40.75, -73.90)
        XCTAssertEqual(SyncCoordinator.conflicting([guestCopy], favorites: [other, account]), [guestCopy])
        XCTAssertTrue(SyncCoordinator.conflicting([guestCopy], favorites: [other]).isEmpty, "a place the account lacks: none")
        let plain = place("Joe's Coffee", "Coffee shop", 40.7002, -73.90)
        XCTAssertTrue(SyncCoordinator.conflicting([guestCopy], favorites: FavoritesStore.merging([plain], with: [guestCopy])).isEmpty,
                      "details the import gave: none")

        let taken = FavoritesStore.takingDetails([other, account], from: [guestCopy])
        XCTAssertEqual(taken.map(\.id), [other.id, account.id], "nothing added or removed")
        XCTAssertEqual(taken[1].customTitle, "Mom's coffee")
        XCTAssertEqual(taken[1].emoji, "☕️")
        XCTAssertEqual(taken[1].colorHex, "#FF0000", "a detail the guest copy lacks stays")
        XCTAssertEqual(taken[1].role, .work)
        XCTAssertEqual(taken[0], other)
        let offered = SyncSnapshot(favorites: [guestCopy], recents: [], updatedAt: Date())
        XCTAssertEqual(SyncCoordinator.kept(offered, favorites: taken, recents: []).favorites, [guestCopy])
        XCTAssertTrue(SyncCoordinator.conflicting([guestCopy], favorites: taken).isEmpty)
        XCTAssertEqual(FavoritesStore.takingDetails(taken, from: [guestCopy]), taken, "a second time changes nothing")

        let store = FavoritesStore(store: MemoryKV())
        store.applySynced([other, account])
        store.takeDetails(from: [guestCopy])
        XCTAssertEqual(store.favorites, taken)
    }

    /// A guest recent comes off only when the account's recents hold its group by the recents
    /// merge's own grouping: R10 at one end of a chain (R10, R20, R30 each 90 m apart) is no group
    /// with R20, so once the merge pushed it past the newest ten it stays, though R20 is 90 m away.
    func testKeptRecentsFollowTheMergesGroups() {
        func visit(_ metresNorth: Double, minutesAgo: Double) -> RecentSearch {
            RecentSearch(id: UUID(), title: "Joe's Coffee", subtitle: "Coffee shop",
                         latitude: 40.70 + metresNorth / 111_000, longitude: -73.90,
                         date: Date().addingTimeInterval(-minutesAgo * 60))
        }
        let r10 = visit(0, minutesAgo: 100), r20 = visit(90, minutesAgo: 20), r30 = visit(180, minutesAgo: 30)
        XCTAssertTrue(r20.isSameNamedPlace(as: r10))
        XCTAssertFalse(r30.isSameNamedPlace(as: r10))
        let newer = (1...8).map { recent("Newer \($0)", minutesAgo: Double($0)) }
        let merged = RecentSearchesStore.merging(newer + [r20, r30], with: [r10])
        XCTAssertFalse(merged.contains { $0.id == r10.id }, "the chain is three places: R10, the oldest, is past the ten")
        XCTAssertTrue(merged.contains { $0.id == r20.id } && merged.contains { $0.id == r30.id })
        let offered = SyncSnapshot(favorites: [], recents: [r10], updatedAt: Date())
        XCTAssertTrue(SyncCoordinator.kept(offered, favorites: [], recents: merged).recents.isEmpty,
                      "the account doesn't hold R10's place: it stays a guest recent")

        // Without R30 the two visits are one place, the account keeps the newer: R10 comes off.
        let held = RecentSearchesStore.merging(newer + [r20], with: [r10])
        XCTAssertFalse(held.contains { $0.id == r10.id })
        XCTAssertEqual(SyncCoordinator.kept(offered, favorites: [], recents: held).recents, [r10])
        // Held exactly: always off, whatever else is near.
        XCTAssertEqual(SyncCoordinator.kept(offered, favorites: [], recents: [r20, r30, r10]).recents, [r10])
    }

    /// A search result with a street line under its name, as a search answer has.
    private func searched(_ title: String, _ latitude: Double, _ longitude: Double) -> SearchResult {
        let placemark = MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
                                    addressDictionary: ["SubThoroughfare": "123", "Thoroughfare": "Main St", "City": "Orlando"])
        let item = MKMapItem(placemark: placemark)
        item.name = title
        return SearchResult(mapItem: item)
    }

    /// A business saved from a search answer (with its street line), reopened from Favorites or
    /// Recents, is that favorite: its star is lit and unsaves it, rather than saving a second copy.
    func testASavedBusinessReopenedFromItsListShowsItsStar() throws {
        let answer = searched("Smile Dental", 40.75360, -73.98380)
        XCTAssertTrue(answer.subtitle.contains("Main St"), "the fixture carries a street line")
        let store = FavoritesStore(store: MemoryKV())
        store.toggle(answer)
        let saved = try XCTUnwrap(store.favorites.first)

        let reopened = SearchViewModel.reopened(saved)
        XCTAssertEqual(reopened.subtitle, saved.subtitle, "the saved subtitle comes back with it")
        XCTAssertTrue(store.isFavorite(reopened))
        XCTAssertEqual(store.favorite(matching: reopened)?.id, saved.id)
        store.toggle(reopened)
        XCTAssertTrue(store.favorites.isEmpty, "unsaving the reopened place removed that favorite")

        store.toggle(answer)
        let again = try XCTUnwrap(store.favorites.first)
        let recent = RecentSearch(id: UUID(), title: answer.title, subtitle: answer.subtitle,
                                  latitude: answer.coordinate.latitude, longitude: answer.coordinate.longitude, date: Date())
        let fromRecents = SearchViewModel.reopened(recent)
        XCTAssertEqual(fromRecents.subtitle, answer.subtitle)
        XCTAssertEqual(store.favorite(matching: fromRecents)?.id, again.id)
        store.toggle(fromRecents)
        XCTAssertTrue(store.favorites.isEmpty)

        // A favorite that carries a full address reopens with it too.
        let withAddress = FavoritePlace(id: saved.id, title: saved.title, subtitle: saved.subtitle, latitude: saved.latitude,
                                    longitude: saved.longitude, address: "123 Main St, Orlando, FL 32801")
        let reopenedWithAddress = SearchViewModel.reopened(withAddress)
        XCTAssertEqual(reopenedWithAddress.addressLine, "123 Main St, Orlando, FL 32801")
        XCTAssertEqual(reopenedWithAddress.subtitle, saved.subtitle)
        XCTAssertFalse(reopenedWithAddress.isAddress, "a business stays a business")
    }

    /// A map tap carries no subtitle: the business saved with its street line at that spot is
    /// still its favorite (the star's loose rule). A copy an older build saved from such a tap is
    /// its own entry to a sync and an import (the strict rule): kept, never folded in.
    func testAMapTapWithoutASubtitleIsTheSavedBusiness() throws {
        let store = FavoritesStore(store: MemoryKV())
        store.toggle(searched("Smile Dental", 40.75360, -73.98380))
        let saved = try XCTUnwrap(store.favorites.first)
        let tap = result("Smile Dental", 40.75362, -73.98380)  // ~2 m, the POI's own position
        XCTAssertEqual(tap.subtitle, "")
        XCTAssertTrue(store.isFavorite(tap))
        XCTAssertEqual(store.favorite(matching: tap)?.id, saved.id)
        store.toggle(tap)
        XCTAssertTrue(store.favorites.isEmpty, "unsaving from the tap removed the favorite")

        // The duplicate an older build saved from the tap: kept by a sync, as its own entry.
        let tapCopy = FavoritePlace(id: UUID(), title: "Smile Dental", subtitle: "", latitude: 40.75362, longitude: -73.98380)
        XCTAssertFalse(saved.isSameNamedPlace(as: tapCopy))
        XCTAssertFalse(tapCopy.isSameNamedPlace(as: saved))
        XCTAssertNotNil(saved.identity.starMatch(for: tapCopy.identity), "but the star still lights for it")
        let merged = SyncSnapshot.merged(local: SyncSnapshot(favorites: [saved], recents: [], updatedAt: Date()),
                                         remote: SyncSnapshot(favorites: [tapCopy], recents: [], updatedAt: Date()),
                                         base: .empty)
        XCTAssertEqual(merged.favorites.map(\.id), [saved.id, tapCopy.id])
        let r1 = RecentSearch(id: UUID(), title: "Smile Dental", subtitle: "123 Main St, Orlando", latitude: 40.75360,
                              longitude: -73.98380, date: Date())
        let r2 = RecentSearch(id: UUID(), title: "Smile Dental", subtitle: "", latitude: 40.75362, longitude: -73.98380,
                              date: Date().addingTimeInterval(-60))
        XCTAssertEqual(RecentSearchesStore.merging([r1], with: [r2]).map(\.id), [r1.id, r2.id])

        // The star is still bounded: two non-empty subtitles must be equal, an empty one reaches
        // only 30 m, and without a position on either side the subtitles must be equal.
        let elsewhere = PlaceIdentity(title: "Smile Dental", subtitle: "9 Elm St, Orlando", isAddress: false, address: nil,
                                      latitude: 40.75400, longitude: -73.98380)  // ~45 m
        XCTAssertNil(saved.identity.starMatch(for: elsewhere))
        let farTap = FavoritePlace(id: UUID(), title: "Smile Dental", subtitle: "", latitude: 40.76360, longitude: -73.98380)
        XCTAssertNil(saved.identity.starMatch(for: farTap.identity), "1 km off is another branch")
        let unplaced = FavoritePlace(id: UUID(), title: "Smile Dental", subtitle: "", latitude: 0, longitude: 0)
        let unplacedSaved = FavoritePlace(id: UUID(), title: "Smile Dental", subtitle: "123 Main St, Orlando", latitude: 0, longitude: 0)
        XCTAssertNil(unplacedSaved.identity.starMatch(for: unplaced.identity))
        XCTAssertFalse(unplaced.isSameNamedPlace(as: unplacedSaved))
    }

    // MARK: Strict and loose place identity

    /// Two branches with one name 67 m apart, each with its street line and a custom name, and a
    /// copy saved from a map tap between them with no subtitle.
    private func branches() -> (a: FavoritePlace, b: FavoritePlace, c: FavoritePlace) {
        var a = FavoritePlace(id: UUID(), title: "Starbucks", subtitle: "123 Main St", latitude: 40.75000, longitude: -73.98000)
        a.customTitle = "Morning coffee"
        let b = FavoritePlace(id: UUID(), title: "Starbucks", subtitle: "", latitude: 40.75030, longitude: -73.98000)  // ~33 m from each
        var c = FavoritePlace(id: UUID(), title: "Starbucks", subtitle: "456 Broadway", latitude: 40.75060, longitude: -73.98000)
        c.customTitle = "Office coffee"
        return (a, b, c)
    }

    private func permutations<T>(_ items: [T]) -> [[T]] {
        guard items.count > 1 else { return [items] }
        return items.indices.flatMap { i -> [[T]] in
            var rest = items
            let first = rest.remove(at: i)
            return permutations(rest).map { [first] + $0 }
        }
    }

    /// A copy with no subtitle never joins two branches: in every order, through the collapse
    /// and a sync merge (split between this device and the server too), both branches survive
    /// with their custom names, and the copy without a subtitle stays its own entry.
    func testACopyWithoutASubtitleNeverFoldsTwoBranchesTogether() {
        let (a, b, c) = branches()
        XCTAssertFalse(a.isSameNamedPlace(as: b))
        XCTAssertFalse(b.isSameNamedPlace(as: c))
        XCTAssertFalse(a.isSameNamedPlace(as: c))
        for order in permutations([a, b, c]) {
            let names = order.map(\.title).joined(separator: ",")
            let collapsed = SyncSnapshot.collapsingFavorites(order)
            XCTAssertEqual(Set(collapsed.map(\.id)), [a.id, b.id, c.id], "collapse, order \(order.map(\.subtitle)) \(names)")
            XCTAssertEqual(collapsed.first { $0.id == a.id }?.customTitle, "Morning coffee")
            XCTAssertEqual(collapsed.first { $0.id == c.id }?.customTitle, "Office coffee")
            let local = SyncSnapshot(favorites: Array(order.prefix(1)), recents: [], updatedAt: Date())
            let remote = SyncSnapshot(favorites: Array(order.dropFirst()), recents: [], updatedAt: Date())
            let merged = SyncSnapshot.merged(local: local, remote: remote, base: .empty).favorites
            XCTAssertEqual(Set(merged.map(\.id)), [a.id, b.id, c.id], "sync, order \(order.map(\.subtitle))")
            XCTAssertEqual(merged.first { $0.id == c.id }?.customTitle, "Office coffee")
            let imported = FavoritesStore.merging(Array(order.prefix(1)), with: Array(order.dropFirst()), skippingNearby: false)
            XCTAssertEqual(Set(imported.map(\.id)), [a.id, b.id, c.id], "legacy import, order \(order.map(\.subtitle))")
            let guest = FavoritesStore.merging(Array(order.prefix(1)), with: Array(order.dropFirst()))
            XCTAssertEqual(Set(guest.map(\.id)), [a.id, b.id, c.id], "guest import, order \(order.map(\.subtitle))")
        }
        // Recents the same way, through a sync and an import, in every order of visits.
        let now = Date()
        for (n, order) in permutations([a, b, c]).enumerated() {
            let recents = order.enumerated().map { i, f in
                RecentSearch(id: UUID(), title: f.title, subtitle: f.subtitle, latitude: f.latitude, longitude: f.longitude,
                             date: now.addingTimeInterval(-Double(i * 60)))
            }
            let synced = SyncSnapshot.merged(local: SyncSnapshot(favorites: [], recents: Array(recents.prefix(1)), updatedAt: now),
                                             remote: SyncSnapshot(favorites: [], recents: Array(recents.dropFirst()), updatedAt: now),
                                             base: .empty).recents
            XCTAssertEqual(Set(synced.map(\.subtitle)), ["123 Main St", "", "456 Broadway"], "recents sync, order \(n)")
            let merged = RecentSearchesStore.merging(Array(recents.prefix(1)), with: Array(recents.dropFirst()))
            XCTAssertEqual(merged.count, 3, "recents import, order \(n)")
        }
    }

    /// The star's loose rule: a map tap (no subtitle) on the branch 67 m from a saved one isn't
    /// that favorite, and its star saves the other branch rather than unsaving this one. Within
    /// 30 m the tap is the saved place, and of two candidates the nearest wins. Equal subtitles
    /// still reach 100 m.
    func testAMapTapOnAnotherBranchDoesNotLightTheStar() throws {
        let (a, b, _) = branches()
        let store = FavoritesStore(store: MemoryKV())
        store.applySynced([a])
        let otherBranch = result("Starbucks", 40.75060, -73.98000)  // ~67 m
        XCTAssertFalse(store.isFavorite(otherBranch))
        store.toggle(otherBranch)
        XCTAssertEqual(store.favorites.count, 2, "saving the other branch kept A")
        XCTAssertTrue(store.favorites.contains { $0.id == a.id })
        XCTAssertEqual(store.favorite(matching: otherBranch)?.subtitle, "", "the tap now matches its own save")

        store.applySynced([a])
        let nearTap = result("Starbucks", 40.75020, -73.98000)  // ~22 m
        XCTAssertEqual(store.favorite(matching: nearTap)?.id, a.id, "a tap within 30 m lights the saved place")
        XCTAssertFalse(store.isFavorite(result("Starbucks", 40.75030, -73.98000)), "~33 m: out of an empty subtitle's reach")

        store.applySynced([a, b])
        let between = result("Starbucks", 40.75025, -73.98000)  // ~28 m from A, ~6 m from B
        XCTAssertEqual(store.favorite(matching: between)?.id, b.id, "the nearest wins")
        store.toggle(between)
        XCTAssertEqual(store.favorites.map(\.id), [a.id], "unsaving removed only the nearest")

        let sameSubtitle = PlaceIdentity(title: "Starbucks", subtitle: "123 Main St", isAddress: false, address: nil,
                                         latitude: 40.75060, longitude: -73.98000)
        XCTAssertNotNil(a.identity.starMatch(for: sameSubtitle), "equal subtitles reach 100 m")
    }

    /// The legacy import takes a "Starbucks" with no subtitle 33 m from the account's branch for
    /// another place: added, with its custom name, never skipped and lost. A copy it does skip
    /// (the same place; the legacy list is then deleted) gives the account's copy the custom
    /// details it lacks, and never overwrites one the account set.
    func testTheLegacyImportKeepsACopyWithoutASubtitleAndFillsASkippedOnesDetails() throws {
        let (a, _, _) = branches()
        var accountBranch = a
        accountBranch.customTitle = nil
        var legacy = FavoritePlace(id: UUID(), title: "Starbucks", subtitle: "", latitude: 40.75030, longitude: -73.98000)
        legacy.customTitle = "Gym coffee"
        let added = FavoritesStore.merging([accountBranch], with: [legacy], skippingNearby: false)
        XCTAssertEqual(added.map(\.id), [accountBranch.id, legacy.id])
        XCTAssertEqual(added.last?.customTitle, "Gym coffee", "its custom name survives")
        XCTAssertNil(added.first?.customTitle, "nothing given to the other branch")
        XCTAssertEqual(FavoritesStore.merging([accountBranch], with: [legacy]).map(\.id), [accountBranch.id, legacy.id],
                       "a guest import doesn't skip it either")
        XCTAssertNil(FavoritesStore.merging([accountBranch], with: [legacy]).first?.customTitle)

        var sameBranch = FavoritePlace(id: UUID(), title: "Starbucks", subtitle: "123 Main St", latitude: 40.75001, longitude: -73.98000)
        sameBranch.customTitle = "Morning coffee"
        sameBranch.emoji = "☕️"
        sameBranch.colorHex = "#00704A"
        let filled = FavoritesStore.merging([accountBranch], with: [sameBranch], skippingNearby: false)
        XCTAssertEqual(filled.map(\.id), [accountBranch.id], "the same place is skipped")
        XCTAssertEqual(filled.first?.customTitle, "Morning coffee")
        XCTAssertEqual(filled.first?.emoji, "☕️")
        XCTAssertEqual(filled.first?.colorHex, "#00704A")
        XCTAssertEqual(FavoritesStore.merging([accountBranch], with: [sameBranch]).first?.customTitle, "Morning coffee",
                       "a guest import, whose skipped copy comes off the guest list, fills the same way")
        var named = accountBranch
        named.customTitle = "Mine"
        let kept = FavoritesStore.merging([named], with: [sameBranch], skippingNearby: false)
        XCTAssertEqual(kept.first?.customTitle, "Mine", "the account's own name wins")
        XCTAssertEqual(kept.first?.emoji, "☕️", "a field it lacked is still filled")
        // The same id fills the same way, and through the store.
        var sameID = accountBranch
        sameID.emoji = "🏃"
        XCTAssertEqual(FavoritesStore.merging([accountBranch], with: [sameID], skippingNearby: false).first?.emoji, "🏃")
        let store = FavoritesStore(store: MemoryKV())
        store.applySynced([accountBranch])
        store.importFavorites([sameBranch], skippingNearby: false)
        XCTAssertEqual(store.favorites.first?.customTitle, "Morning coffee", "the store saves the filled details")
    }

    /// An empty subtitle never stands in for the title: a dentist and a bank at one spot (0 m),
    /// both from map taps, are two places to the star, a sync and an import.
    func testADentistAndABankWithEmptySubtitlesStayTwoPlaces() throws {
        let dentist = FavoritePlace(id: UUID(), title: "Smile Dental", subtitle: "", latitude: 40.75360, longitude: -73.98380)
        let bank = FavoritePlace(id: UUID(), title: "Chase Bank", subtitle: "", latitude: 40.75360, longitude: -73.98380)
        XCTAssertFalse(dentist.isSameNamedPlace(as: bank))
        XCTAssertNil(dentist.identity.starMatch(for: bank.identity))
        let store = FavoritesStore(store: MemoryKV())
        store.applySynced([dentist])
        let bankTap = result("Chase Bank", 40.75360, -73.98380)
        XCTAssertFalse(store.isFavorite(bankTap))
        store.toggle(bankTap)
        XCTAssertEqual(store.favorites.map(\.title), ["Smile Dental", "Chase Bank"], "saving the bank kept the dentist")
        let merged = SyncSnapshot.merged(local: SyncSnapshot(favorites: [dentist], recents: [], updatedAt: Date()),
                                         remote: SyncSnapshot(favorites: [bank], recents: [], updatedAt: Date()),
                                         base: .empty)
        XCTAssertEqual(merged.favorites.map(\.id), [dentist.id, bank.id])
        XCTAssertEqual(FavoritesStore.merging([dentist], with: [bank], skippingNearby: false).map(\.id), [dentist.id, bank.id])
    }

    /// A guest import never skips another business at one spot, nor hands its Home or Work to one:
    /// the bank's Home stays the bank's, added rather than given to the dentist. The same name
    /// still carries it.
    func testAGuestImportNeverGivesARoleToAnotherBusiness() throws {
        let dentist = place("Smile Dental", "Suite 200", 40.75360, -73.98380)
        var bank = place("First Bank", "Ground floor", 40.75360, -73.98380)
        bank.role = .home
        let merged = FavoritesStore.merging([dentist], with: [bank])
        XCTAssertEqual(merged.map(\.id), [dentist.id, bank.id], "added, not skipped")
        XCTAssertNil(merged[0].role, "the dentist didn't take the bank's Home")
        XCTAssertEqual(merged[1].role, .home)
        // Without a role it's added too: only an address renamed at one spot is skipped.
        bank.role = nil
        XCTAssertEqual(FavoritesStore.merging([dentist], with: [bank]).map(\.id), [dentist.id, bank.id])
        // The same name nearby still carries its role to the account's copy.
        var sameName = place("Smile Dental", "Suite 200", 40.75361, -73.98380)
        sameName.role = .home
        let carried = FavoritesStore.merging([dentist], with: [sameName])
        XCTAssertEqual(carried.map(\.id), [dentist.id])
        XCTAssertEqual(carried.first?.role, .home)
        // The account already holds Home: it stays there, and the bank is added without it.
        var office = place("Office", "HQ", 40.70000, -74.00000)
        office.role = .home
        bank.role = .home
        let held = FavoritesStore.merging([dentist, office], with: [bank])
        XCTAssertEqual(held.map(\.id), [dentist.id, office.id, bank.id])
        XCTAssertEqual(held.filter { $0.role == .home }.map(\.id), [office.id])
    }

    /// The same id holding another role than the account's copy: the incoming role is kept on a
    /// copy (under a new id), never dropped; one the account already holds elsewhere isn't doubled.
    func testAnIDMatchWithAnotherRoleKeepsBothRoles() throws {
        var mine = place("Smile Dental", "Suite 200", 40.75360, -73.98380)
        mine.role = .home
        var theirs = mine
        theirs.role = .work
        let merged = FavoritesStore.merging([mine], with: [theirs], skippingNearby: false)
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].id, mine.id)
        XCTAssertEqual(merged[0].role, .home, "the account's role stays")
        XCTAssertNotEqual(merged[1].id, mine.id, "one id never names two entries")
        XCTAssertEqual(merged[1].role, .work, "the incoming role isn't lost")
        XCTAssertEqual(merged[1].title, mine.title)
        XCTAssertEqual(FavoritesStore.merging([mine], with: [theirs]).map(\.role), [.home, .work], "a guest import too")
        // The account holds Work elsewhere: the incoming copy has nothing to keep and is skipped.
        var office = place("Office", "HQ", 40.70000, -74.00000)
        office.role = .work
        XCTAssertEqual(FavoritesStore.merging([mine, office], with: [theirs]).map(\.id), [mine.id, office.id])
        // Through the store, and the guest copy then comes off the guest list (it's held exactly).
        let store = FavoritesStore(store: MemoryKV())
        store.applySynced([mine])
        store.importFavorites([theirs])
        XCTAssertEqual(store.favorite(with: .home)?.id, mine.id)
        XCTAssertEqual(store.favorite(with: .work)?.title, "Smile Dental")
        let offered = SyncSnapshot(favorites: [theirs], recents: [], updatedAt: Date())
        XCTAssertEqual(SyncCoordinator.kept(offered, favorites: store.favorites, recents: []).favorites.map(\.id), [theirs.id])
    }

    func testAnotherStoreOnTheSameListSeesASyncedChange() {
        let location = UserDataLocation(guest: MemoryKV(), accounts: MemoryKV())
        let phone = FavoritesStore(location: location, scope: .account("a"), followsAccount: false)
        let car = FavoritesStore(location: location, scope: .account("a"), followsAccount: false)
        let otherAccount = FavoritesStore(location: location, scope: .account("b"), followsAccount: false)
        phone.applySynced([favorite("From the server")])
        XCTAssertEqual(car.favorites.map(\.title), ["From the server"], "the car's list follows a sync applied on the phone")
        XCTAssertTrue(otherAccount.favorites.isEmpty)
    }

    // MARK: Order-independent collapse

    /// Three copies of one name and street line, 90 m apart in a row: A and B match, B and C
    /// match, A and C (180 m) don't. Each has its own custom name.
    private func airportChain() -> [FavoritePlace] {
        ["Gate 10 coffee", "Gate 20 coffee", "Gate 30 coffee"].enumerated().map { i, name in
            var copy = FavoritePlace(id: UUID(), title: "Starbucks", subtitle: "1 Airport Blvd",
                                     latitude: 28.43000 + Double(i) * 0.00081, longitude: -81.30000)
            copy.customTitle = name
            return copy
        }
    }

    /// The strict rule's 100 m isn't transitive, so nothing collapses the chain pair by pair: in
    /// every order, through the collapse, a sync (split between this device and the server), the
    /// legacy and guest imports and the recents merges, all three stay with their custom names.
    func testAChainPastOneHundredMetresStaysWholeInEveryOrder() {
        let chain = airportChain()
        let (a, b, c) = (chain[0], chain[1], chain[2])
        XCTAssertTrue(a.isSameNamedPlace(as: b))
        XCTAssertTrue(b.isSameNamedPlace(as: c))
        XCTAssertFalse(a.isSameNamedPlace(as: c))
        let ids: Set = [a.id, b.id, c.id]
        let names: Set = ["Gate 10 coffee", "Gate 20 coffee", "Gate 30 coffee"]
        let orders = permutations(chain)
        XCTAssertEqual(orders.count, 6)
        for order in orders {
            let label = order.compactMap(\.customTitle).joined(separator: ", ")
            let collapsed = SyncSnapshot.collapsingFavorites(order)
            XCTAssertEqual(Set(collapsed.map(\.id)), ids, "collapse: \(label)")
            XCTAssertEqual(Set(collapsed.compactMap(\.customTitle)), names, "collapse: \(label)")
            XCTAssertEqual(collapsed.map(\.id), order.map(\.id), "nothing moves: \(label)")
            for split in 1..<3 {
                let local = SyncSnapshot(favorites: Array(order.prefix(split)), recents: [], updatedAt: Date())
                let remote = SyncSnapshot(favorites: Array(order.dropFirst(split)), recents: [], updatedAt: Date())
                let merged = SyncSnapshot.merged(local: local, remote: remote, base: .empty).favorites
                XCTAssertEqual(Set(merged.compactMap(\.customTitle)), names, "sync \(split): \(label)")
                let legacy = FavoritesStore.merging(Array(order.prefix(split)), with: Array(order.dropFirst(split)),
                                                    skippingNearby: false)
                XCTAssertEqual(Set(legacy.map(\.id)), ids, "legacy import \(split): \(label)")
                let guest = FavoritesStore.merging(Array(order.prefix(split)), with: Array(order.dropFirst(split)))
                XCTAssertEqual(Set(guest.map(\.id)), ids, "guest import \(split): \(label)")
            }
        }
        let now = Date()
        for (n, order) in orders.enumerated() {
            let visits = order.enumerated().map { i, f in
                RecentSearch(id: f.id, title: f.title, subtitle: f.subtitle, latitude: f.latitude, longitude: f.longitude,
                             date: now.addingTimeInterval(-Double(i * 60)))
            }
            let synced = SyncSnapshot.merged(local: SyncSnapshot(favorites: [], recents: Array(visits.prefix(1)), updatedAt: now),
                                             remote: SyncSnapshot(favorites: [], recents: Array(visits.dropFirst()), updatedAt: now),
                                             base: .empty).recents
            XCTAssertEqual(Set(synced.map(\.id)), ids, "recents sync, order \(n)")
            XCTAssertEqual(Set(RecentSearchesStore.merging(Array(visits.prefix(1)), with: Array(visits.dropFirst())).map(\.id)), ids,
                           "recents import, order \(n)")
        }
    }

    /// Copies that all match one another (40 m end to end) are one place in every order: the
    /// earliest kept, with the details and role it lacks taken from the others.
    func testCopiesThatAllMatchCollapseToTheEarliestInEveryOrder() {
        let tight = airportChain().enumerated().map { i, copy -> FavoritePlace in
            var near = FavoritePlace(id: copy.id, title: copy.title, subtitle: copy.subtitle,
                                     latitude: 28.43000 + Double(i) * 0.00018, longitude: copy.longitude)
            if i == 1 { near.emoji = "☕️" }
            if i == 2 { near.customTitle = "Gate 30 coffee"; near.role = .work }
            return near
        }
        for order in permutations(tight) {
            let collapsed = SyncSnapshot.collapsingFavorites(order)
            XCTAssertEqual(collapsed.map(\.id), [order[0].id], "the earliest copy is kept")
            XCTAssertEqual(collapsed.first?.role, .work, "the role isn't lost")
            XCTAssertEqual(collapsed.first?.emoji, "☕️", "nor the emoji")
            XCTAssertNotNil(collapsed.first?.customTitle)
            let legacy = FavoritesStore.merging([order[0]], with: Array(order.dropFirst()), skippingNearby: false)
            XCTAssertEqual(legacy.map(\.id), [order[0].id])
            XCTAssertEqual(legacy.first?.emoji, "☕️")
            XCTAssertEqual(legacy.first?.role, .work)
            XCTAssertEqual(RecentSearchesStore.merging([], with: order.enumerated().map { i, f in
                RecentSearch(id: f.id, title: f.title, subtitle: f.subtitle, latitude: f.latitude, longitude: f.longitude,
                             date: Date(timeIntervalSince1970: 1_800_000_000 - Double(i)))
            }).map(\.id), [order[0].id], "the newest visit is kept")
        }
    }

    /// The grouping itself: a chain splits into its entries, copies that all match are one group,
    /// one id is one entry even inside a chain, and the groups come in list order.
    func testPlacesGroupsWholeCliquesOnly() {
        let chain = airportChain()
        let same = { (x: FavoritePlace, y: FavoritePlace) in x.isSameNamedPlace(as: y) }
        XCTAssertEqual(PlaceIdentity.places(in: chain, id: \.id, isSame: same), [[0], [1], [2]])
        XCTAssertEqual(PlaceIdentity.places(in: [chain[0], chain[1]], id: \.id, isSame: same), [[0, 1]])
        var again = chain[2]
        again.colorHex = "#00FF00"
        XCTAssertEqual(PlaceIdentity.places(in: chain + [again], id: \.id, isSame: same), [[0], [1], [2, 3]])
        XCTAssertEqual(PlaceIdentity.places(in: [FavoritePlace](), id: \.id, isSame: same), [])
    }

    // MARK: Guest import of another business

    /// A bank under a saved dentist is imported, so its guest copy comes off the guest list and
    /// the import isn't offered again at the next sign-in. Its recent the same way.
    @MainActor
    func testAnotherBusinessAtOneSpotIsImportedAndNotOfferedAgain() {
        let guest = MemoryKV(), accounts = MemoryKV()
        let location = UserDataLocation(guest: guest, accounts: accounts)
        let favorites = FavoritesStore(location: location, scope: .guest, followsAccount: true)
        let recents = RecentSearchesStore(location: location, scope: .guest, followsAccount: true)
        let bank = place("First Bank", "Ground floor", 40.75360, -73.98380)
        let bankVisit = RecentSearch(id: UUID(), title: "First Bank", subtitle: "Ground floor", latitude: 40.75360,
                                     longitude: -73.98380, date: Date())
        favorites.applySynced([bank])
        recents.applySynced([bankVisit])
        let accountStore = AccountStore(store: MemoryKV())
        let coordinator = SyncCoordinator(favoritesStore: favorites, recentsStore: recents, accountStore: accountStore,
                                          backend: StubBackend(configured: false), baseDefaults: flags, location: location,
                                          clearWidget: {}, clearFeedback: { _ in })
        favorites.onChange = nil
        recents.onChange = nil
        let account = Account(id: "11111111-aaaa-4bbb-8ccc-444444444444", provider: .apple)
        let offered = UserDataVault.guestSnapshot(location: location)
        accountStore.signIn(account)
        defer { accountStore.signOut() }
        let dentist = place("Smile Dental", "Suite 200", 40.75360, -73.98380)
        favorites.applySynced([dentist])
        recents.applySynced([RecentSearch(id: UUID(), title: "Smile Dental", subtitle: "Suite 200", latitude: 40.75360,
                                          longitude: -73.98380, date: Date().addingTimeInterval(-60))])
        coordinator.offerGuestImport(offered)
        XCTAssertEqual(coordinator.pendingGuestImport, .init(favorites: 1, recents: 1))
        coordinator.importGuestData()
        XCTAssertEqual(favorites.favorites.map(\.title), ["Smile Dental", "First Bank"])
        XCTAssertEqual(Set(recents.recents.map(\.title)), ["Smile Dental", "First Bank"])
        // The next sign-in offers what is left on the guest list: nothing.
        coordinator.offerGuestImport(UserDataVault.guestSnapshot(location: location))
        XCTAssertNil(coordinator.pendingGuestImport, "not offered again")
    }

    // MARK: The star across subtitles and addresses

    /// The web (Mapbox's `place_formatted`) and iOS (a placemark's street line) write one place's
    /// subtitle differently: the same title within 10 m is the saved place whatever the subtitles
    /// say. Farther, or under another title, it isn't. The strict merge rule doesn't change.
    func testTheStarMatchesTheSameTitleAtOneSpotWhateverTheSubtitles() {
        let saved = place("Smile Dental", "Suite 200, 123 Main St", 40.75360, -73.98380)
        func shown(_ title: String, _ subtitle: String, _ latitude: Double) -> PlaceIdentity {
            PlaceIdentity(title: title, subtitle: subtitle, isAddress: false, address: nil, latitude: latitude, longitude: -73.98380)
        }
        XCTAssertNotNil(saved.identity.starMatch(for: shown("Smile Dental", "123 Main St, New York, NY 10018", 40.75366)),
                        "~7 m, the web's subtitle")
        XCTAssertNil(saved.identity.starMatch(for: shown("Smile Dental", "123 Main St, New York, NY 10018", 40.75380)),
                     "~22 m: another subtitle is another branch")
        XCTAssertNil(saved.identity.starMatch(for: shown("Chase Bank", "123 Main St, New York, NY 10018", 40.75360)),
                     "another title at the very spot")
        let webCopy = place("Smile Dental", "123 Main St, New York, NY 10018", 40.75366, -73.98380)
        XCTAssertFalse(saved.isSameNamedPlace(as: webCopy), "a merge still needs equal subtitles")
    }

    /// Another name for a saved address needs the full addresses not to disagree, even at one
    /// spot: "102 Main St" 0 m from a saved "100 Main St" is another door.
    func testTheAddressStarNeedsTheFullAddressesToAgreeAtOneSpot() {
        let saved = address("100 Main St", "100 Main St, Springfield, NJ", 40.75000, -73.98000)
        let otherDoor = PlaceIdentity(title: "102 Main St", subtitle: "", isAddress: true, address: "102 Main St, Springfield, NJ",
                                      latitude: 40.75000, longitude: -73.98000)
        XCTAssertNil(saved.identity.starMatch(for: otherDoor))
        let unknown = PlaceIdentity(title: "100 Main Street", subtitle: "", isAddress: true, address: nil,
                                    latitude: 40.75000, longitude: -73.98000)
        XCTAssertNotNil(saved.identity.starMatch(for: unknown), "an unknown full address doesn't disagree")
    }
}

// MARK: - Widget owner

final class WidgetOwnerTests: XCTestCase {
    func testTheWidgetShowsOnlyTheOpenPersonsTripAndHome() throws {
        let suite = "WidgetOwnerTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let trip = NavigationWidgetDataStore.TripSnapshot(arrivalDate: .now.addingTimeInterval(600), remainingMinutes: 10)

        NavigationWidgetDataStore.publish(trip, defaults: defaults)
        XCTAssertNil(NavigationWidgetDataStore.currentSnapshot(defaults: defaults), "nobody set as owner yet: nothing published")

        NavigationWidgetDataStore.setOwner(UserDataScope.guest.widgetOwner, newSession: true, defaults: defaults)
        NavigationWidgetDataStore.publish(trip, defaults: defaults)
        NavigationWidgetDataStore.setHomeSaved(true, defaults: defaults)
        XCTAssertEqual(NavigationWidgetDataStore.currentSnapshot(defaults: defaults)?.remainingMinutes, 10)
        XCTAssertTrue(NavigationWidgetDataStore.isHomeSaved(defaults: defaults))

        // Signed in: the guest's trip and Home stop showing at once, cleared or not.
        let account = UserDataScope.account("AAAAAAAA-1111-4222-8333-444455556666")
        NavigationWidgetDataStore.setOwner(account.widgetOwner, newSession: true, defaults: defaults)
        XCTAssertNil(NavigationWidgetDataStore.currentSnapshot(defaults: defaults))
        XCTAssertFalse(NavigationWidgetDataStore.isHomeSaved(defaults: defaults))
        NavigationWidgetDataStore.setHomeSaved(true, defaults: defaults)
        XCTAssertTrue(NavigationWidgetDataStore.isHomeSaved(defaults: defaults), "the account's own Home")
        XCTAssertNotEqual(account.widgetOwner, UserDataScope.account("bbbbbbbb-1111-4222-8333-444455556666").widgetOwner)
    }
}

// MARK: - kovamaps://home

final class DriveHomeLinkTests: XCTestCase {
    /// Any app can open a `kovamaps://` link (or register the scheme and replay one), so no link
    /// routes on its own: the phone asks first, whatever the link carries.
    func testNoLinkStartsDirectionsWithoutAYes() {
        for link in ["kovamaps://home", "KOVAMAPS://HOME", "kovamaps://home?t=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
                     "kovamaps://home/extra?x=1"] {
            XCTAssertEqual(KovaLink.phoneAction(for: URL(string: link)!), .confirmDriveHome, link)
        }
        XCTAssertEqual(KovaLink.phoneAction(for: URL(string: "kovamaps://carplay")!), .ignore)
        XCTAssertEqual(KovaLink.phoneAction(for: URL(string: "com.googleusercontent.apps.123:/oauth?code=x")!), .notKova)
        XCTAssertEqual(KovaLink.phoneAction(for: URL(string: "https://kovamaps.com/home")!), .notKova)
    }

    /// The widget's Drive Home is an App Intent, run by the system for a tap on Kova's widget.
    @MainActor
    func testTheWidgetsDriveHomeIsAnIntentThatNeedsAHome() throws {
        XCTAssertTrue(DriveHomeIntent.openAppWhenRun)
        XCTAssertFalse(DriveHomeIntent.isDiscoverable, "not offered in Shortcuts")
        let noHome = FavoritesStore(store: MemoryKV())
        XCTAssertThrowsError(try DriveHome.start(favorites: noHome))

        let store = FavoritesStore(store: MemoryKV())
        store.applySynced([favorite("Apartment", role: .home)])
        PendingIntent.shared.request = nil
        defer { PendingIntent.shared.request = nil }
        try DriveHome.start(favorites: store)
        if !CarScreen.shared.isConnected {
            XCTAssertEqual(PendingIntent.shared.request, .shortcut(.home))
        }
    }
}

// MARK: - Links from Tower

final class RemoteLinkTests: XCTestCase {
    func testOnlyHTTPSOnKovaAndAppleHosts() {
        for ok in ["https://kovamaps.com", "https://kovamaps.com/news?x=1", "https://app.kovamaps.com/a", "https://tower.kovamaps.com",
                   "https://apps.apple.com/app/id6827830148", "https://testflight.apple.com/join/abc", "HTTPS://KOVAMAPS.COM/x"] {
            XCTAssertNotNil(RemoteConfig.webURL(ok), ok)
        }
        for bad in ["http://kovamaps.com", "https://kovamaps.com.evil.example", "https://evilkovamaps.com", "https://x.com",
                    "https://apple.com", "https://www.apple.com/app", "javascript:alert(1)", "kovamaps://home", "tel:911",
                    "https://user:pass@kovamaps.com", "https://kovamaps.com:8443/x", "ftp://kovamaps.com", "//kovamaps.com", ""] {
            XCTAssertNil(RemoteConfig.webURL(bad), bad)
        }
    }

    func testAnnouncementWithAForeignLinkKeepsItsTextButNotTheLink() throws {
        let data = Data(#"[{"key":"announcement","value":{"enabled":true,"title":"Hi","body":"x","level":"info","url":"https://phish.example/login"}}]"#.utf8)
        let config = try XCTUnwrap(RemoteConfig.parse(data))
        XCTAssertEqual(config.announcement.title, "Hi")
        XCTAssertNil(config.announcement.url)
    }
}

// MARK: - Traffic reports and feedback

final class ReportPrivacyTests: XCTestCase {
    func testIsMineOnlyMatchesTheCallersOwnUnmaskedId() {
        let me = UUID()
        XCTAssertTrue(SupabaseBackend.isMine(reporter: me.uuidString.lowercased(), me: me), "Postgres sends lower case")
        XCTAssertTrue(SupabaseBackend.isMine(reporter: me.uuidString, me: me))
        XCTAssertFalse(SupabaseBackend.isMine(reporter: "00000000-0000-0000-0000-000000000000", me: me), "masked: someone else's")
        XCTAssertFalse(SupabaseBackend.isMine(reporter: "00000000-0000-0000-0000-000000000000", me: SupabaseBackend.maskedReporter))
        XCTAssertFalse(SupabaseBackend.isMine(reporter: UUID().uuidString, me: me))
        XCTAssertFalse(SupabaseBackend.isMine(reporter: nil, me: me))
        XCTAssertFalse(SupabaseBackend.isMine(reporter: "garbage", me: me))
        XCTAssertFalse(SupabaseBackend.isMine(reporter: me.uuidString, me: nil), "signed out, nothing is yours")
    }

    func testScreenshotNameMatchesTheStorageRule() throws {
        let rule = try NSRegularExpression(pattern: #"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.jpg$"#)
        for _ in 0..<50 {
            let id = UUID()
            let path = SupabaseBackend.screenshotPath(for: id)
            XCTAssertEqual(rule.numberOfMatches(in: path, range: NSRange(path.startIndex..., in: path)), 1, path)
            XCTAssertEqual(path, id.uuidString.lowercased() + ".jpg", "the row's screenshot_path must be lower(id) || '.jpg'")
        }
    }
}

// MARK: - File protection

final class FileProtectionTests: XCTestCase {
    func testLocationFilesAreWrittenWithTheProtectionClass() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("protection-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try FileProtection.write(Data("{}".utf8), to: url)
        XCTAssertTrue(FileProtection.writeOptions.contains(.completeFileProtectionUntilFirstUserAuthentication))
        XCTAssertTrue(FileProtection.writeOptions.contains(.atomic))
        // The simulator doesn't always report a class; where it does, it is the one asked for.
        if let level = FileProtection.protection(of: url) {
            XCTAssertTrue(level == .completeUntilFirstUserAuthentication || level == .complete, "\(level)")
        }
        XCTAssertTrue(FileProtection.protect(url))
    }

    func testARewriteKeepsAStrongerClass() {
        XCTAssertEqual(FileProtection.options(replacing: .complete), [.atomic, .completeFileProtection])
        XCTAssertEqual(FileProtection.options(replacing: .completeUnlessOpen), [.atomic, .completeFileProtectionUnlessOpen])
        XCTAssertEqual(FileProtection.options(replacing: nil), FileProtection.writeOptions)
        XCTAssertEqual(FileProtection.options(replacing: FileProtectionType.none), FileProtection.writeOptions)
        XCTAssertEqual(FileProtection.options(replacing: .completeUntilFirstUserAuthentication), FileProtection.writeOptions)
    }

    func testOlderFilesAreUpgradedThroughoutButNeverDowngraded() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("protection-tree-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let nested = root.appendingPathComponent("a/b", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        let deep = nested.appendingPathComponent("trip.json")
        let strong = root.appendingPathComponent("strong.json")
        try Data("{}".utf8).write(to: deep, options: .noFileProtection)
        try Data("{}".utf8).write(to: strong, options: .completeFileProtection)

        FileProtection.protectTree(at: [root])

        // The simulator doesn't always report a class; where it does, check it.
        if let level = FileProtection.protection(of: deep) {
            XCTAssertEqual(level, .completeUntilFirstUserAuthentication, "a file two levels down is reached")
        }
        if let level = FileProtection.protection(of: strong) {
            XCTAssertEqual(level, .complete, "a stronger class is left alone")
        }
    }
}

// MARK: - Round 4: what's left on the phone

final class WidgetTripPrivacyTests: XCTestCase {
    /// The App Group holds only what the widget shows: the arrival time, not where to.
    func testTheWidgetsTripHoldsNoDestination() throws {
        let suite = "WidgetTripPrivacyTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // An older build's trip, with the name.
        defaults.set(Data(#"{"destinationName":"Alice's home","arrivalDate":0,"remainingMinutes":5}"#.utf8),
                     forKey: "com.danielguzman.waypoint.widget.activeTrip")
        NavigationWidgetDataStore.setOwner(UserDataScope.guest.widgetOwner, newSession: true, defaults: defaults)
        XCTAssertNil(defaults.object(forKey: "com.danielguzman.waypoint.widget.activeTrip"), "the old copy is deleted")

        NavigationWidgetDataStore.publish(.init(arrivalDate: .now.addingTimeInterval(600), remainingMinutes: 10), defaults: defaults)
        XCTAssertEqual(NavigationWidgetDataStore.currentSnapshot(defaults: defaults)?.remainingMinutes, 10)
        for case let data as Data in defaults.dictionaryRepresentation().values {
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("destinationName"))
        }
    }
}

final class PlaceDataClearingTests: XCTestCase {
    /// Sign-out takes the place cards, nearby lists and routes looked up while signed in;
    /// road data (cameras, limits) says nothing about the person and stays.
    func testSignOutClearsPlaceCachesButNotRoadData() async throws {
        let caches = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
        let place = caches.appendingPathComponent(DiskCache<Int>.fileName(for: "nearby-longlived"))
        let road = caches.appendingPathComponent(DiskCache<Int>.fileName(for: "test-road-data-\(UUID().uuidString)"))
        try Data("{}".utf8).write(to: place)
        try Data("{}".utf8).write(to: road)
        defer { try? FileManager.default.removeItem(at: road) }

        await CacheMaintenance.clearPlaceData()

        XCTAssertFalse(FileManager.default.fileExists(atPath: place.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: road.path))
        XCTAssertTrue(CacheMaintenance.placeDataCaches.isSuperset(of: ["details-v2", "details-by-id-v2", "nearby", "transit-routes", "bicycle-routes"]))
        XCTAssertFalse(CacheMaintenance.placeDataCaches.contains("speed-cameras-v3"))
    }
}

final class LegacyQuarantineTests: XCTestCase {
    private var flags: UserDefaults!
    private var suite: String!

    override func setUp() {
        super.setUp()
        suite = "LegacyQuarantineTests-\(UUID().uuidString)"
        flags = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        flags.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func quarantine(owner: String?, at date: Date?) {
        flags.set(encode(SyncSnapshot(favorites: [favorite("Old")], recents: [], updatedAt: Date())), forKey: UserDataVault.legacyQuarantineKey)
        if let date { flags.set(date, forKey: UserDataVault.legacyQuarantinedAtKey) }
        if let owner { flags.set(owner, forKey: UserDataVault.legacyOwnerKey) }
    }

    func testItIsDeletedAfterItsLifetime() {
        let now = Date()
        quarantine(owner: nil, at: now.addingTimeInterval(-UserDataVault.legacyLifetime + 60))
        XCTAssertNotNil(UserDataVault.legacySnapshot(for: .guest, flags: flags, now: now))
        XCTAssertNil(UserDataVault.legacySnapshot(for: .guest, flags: flags, now: now.addingTimeInterval(120)))
        XCTAssertNotNil(flags.data(forKey: UserDataVault.legacyQuarantineKey), "reading never deletes")
        UserDataVault.expireLegacy(flags: flags, now: now)
        XCTAssertNotNil(flags.data(forKey: UserDataVault.legacyQuarantineKey), "not yet")
        UserDataVault.expireLegacy(flags: flags, now: now.addingTimeInterval(120))
        XCTAssertNil(flags.data(forKey: UserDataVault.legacyQuarantineKey), "expired: deleted, not just hidden")
        XCTAssertNil(flags.object(forKey: UserDataVault.legacyQuarantinedAtKey))
    }

    func testAnUndatedQuarantineStartsItsClockNow() {
        let now = Date()
        quarantine(owner: nil, at: nil)
        XCTAssertNotNil(UserDataVault.legacySnapshot(for: .guest, flags: flags, now: now))
        XCTAssertNil(flags.object(forKey: UserDataVault.legacyQuarantinedAtKey), "reading never writes")
        UserDataVault.expireLegacy(flags: flags, now: now)
        XCTAssertEqual(flags.object(forKey: UserDataVault.legacyQuarantinedAtKey) as? Date, now)
        XCTAssertNil(UserDataVault.legacySnapshot(for: .guest, flags: flags, now: now.addingTimeInterval(UserDataVault.legacyLifetime + 1)))
    }

    func testOnlyTheGuestOrTheUpgradeAccountIsOfferedIt() {
        quarantine(owner: "6f1c0a2e-1111-4222-8333-444455556666", at: Date())
        XCTAssertNotNil(UserDataVault.legacySnapshot(for: .guest, flags: flags))
        XCTAssertNotNil(UserDataVault.legacySnapshot(for: .account("6F1C0A2E-1111-4222-8333-444455556666"), flags: flags))
        XCTAssertNil(UserDataVault.legacySnapshot(for: .account("aaaaaaaa-1111-4222-8333-444455556666"), flags: flags))
    }
}
