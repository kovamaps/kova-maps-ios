import CryptoKit
import XCTest
@testable import Waypoint

private final class MemoryKV: KeyValueStore {
    var storage: [String: Data] = [:]
    func data(forKey defaultName: String) -> Data? { storage[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { storage[defaultName] = value as? Data }
    func removeObject(forKey defaultName: String) { storage[defaultName] = nil }
}

private func favorite(_ title: String, role: FavoritePlace.Role? = nil) -> FavoritePlace {
    var f = FavoritePlace(id: UUID(), title: title, subtitle: "\(title) St", latitude: 40.7, longitude: -73.9)
    f.role = role
    return f
}

private func recent(_ title: String, minutesAgo: Double) -> RecentSearch {
    RecentSearch(id: UUID(), title: title, subtitle: "\(title) Ave", latitude: 40.7, longitude: -73.9,
                 date: Date().addingTimeInterval(-minutesAgo * 60))
}

private func encode<T: Encodable>(_ value: T) -> Data { try! JSONEncoder().encode(value) }

private func guestKey(_ base: String) -> String { UserDataScope.guest.key(base) }

/// An account server in memory. `holdPush` parks each push until `releasePush()`.
private final class StubBackend: AccountBackend, @unchecked Sendable {
    let isConfigured: Bool
    var server = SyncSnapshot.empty
    var failPush = false
    var holdPush = false
    var pushStarted = false
    private var held: CheckedContinuation<Void, Never>?

    init(configured: Bool = true) { isConfigured = configured }

    func pull(for account: Account) async throws -> SyncSnapshot { server }
    func push(_ snapshot: SyncSnapshot, for account: Account) async throws {
        pushStarted = true
        if holdPush { await withCheckedContinuation { held = $0 } }
        if failPush { throw URLError(.notConnectedToInternet) }
        server = snapshot
    }
    func releasePush() { held?.resume(); held = nil }
    func signInWithApple(idToken: String, nonce: String) async throws -> Account { Account(id: "x", provider: .apple) }
    func signInWithGoogle(idToken: String, accessToken: String, nonce: String) async throws -> Account { Account(id: "x", provider: .google) }
    func signOut() async throws {}
    func deleteAccount() async throws {}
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

    func testASignedInPersonKeepsTheirPlacesAndTheGuestListStartsEmpty() throws {
        let guest = MemoryKV(), accounts = MemoryKV()
        let location = UserDataLocation(guest: guest, accounts: accounts)
        let account = Account(id: "6f1c0a2e-1111-4222-8333-444455556666", provider: .apple)
        flags.set(encode(account), forKey: AccountStore.storageKey)
        flags.set(encode(SyncSnapshot.empty), forKey: UserDataVault.syncBaseKey(for: account.id))
        let favorites = [favorite("Home", role: .home), favorite("Gym")]
        let recents = [recent("Cafe", minutesAgo: 5)]
        guest.set(encode(favorites), forKey: UserDataVault.favoritesKey)
        guest.set(encode(recents), forKey: UserDataVault.recentsKey)

        UserDataVault.migrateIfNeeded(location: location, flags: flags)

        let scope = UserDataScope.account(account.id)
        XCTAssertEqual(try JSONDecoder().decode([FavoritePlace].self, from: XCTUnwrap(accounts.data(forKey: scope.key(UserDataVault.favoritesKey)))), favorites)
        XCTAssertEqual(try JSONDecoder().decode([RecentSearch].self, from: XCTUnwrap(accounts.data(forKey: scope.key(UserDataVault.recentsKey)))), recents)
        XCTAssertNil(guest.data(forKey: guestKey(UserDataVault.favoritesKey)), "signed out, the account's places don't show")
        XCTAssertNil(guest.data(forKey: guestKey(UserDataVault.recentsKey)))
        XCTAssertNotNil(guest.data(forKey: UserDataVault.favoritesKey),
                        "the original keys stay: iCloud shares them with this person's devices that haven't migrated")
        XCTAssertNotNil(guest.data(forKey: UserDataVault.recentsKey))
        XCTAssertNil(flags.data(forKey: UserDataVault.syncBaseKey(for: account.id)),
                     "no base: the first sync is a union, nothing is taken for a deletion")
        XCTAssertTrue(flags.bool(forKey: UserDataVault.migrationFlag))

        // Once only: guest places made later stay guest places.
        guest.set(encode([favorite("Later")]), forKey: guestKey(UserDataVault.favoritesKey))
        UserDataVault.migrateIfNeeded(location: location, flags: flags)
        XCTAssertNotNil(guest.data(forKey: guestKey(UserDataVault.favoritesKey)))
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

    func testSignedOutTheOldListIsTheGuestList() throws {
        let guest = MemoryKV(), accounts = MemoryKV()
        let old = [favorite("Home")]
        guest.set(encode(old), forKey: UserDataVault.favoritesKey)
        UserDataVault.migrateIfNeeded(location: UserDataLocation(guest: guest, accounts: accounts), flags: flags)
        XCTAssertEqual(try JSONDecoder().decode([FavoritePlace].self, from: XCTUnwrap(guest.data(forKey: guestKey(UserDataVault.favoritesKey)))), old)
        XCTAssertNotNil(guest.data(forKey: UserDataVault.favoritesKey), "the original is left alone")
        XCTAssertTrue(accounts.storage.isEmpty)
        XCTAssertEqual(UserDataVault.guestSnapshot(location: UserDataLocation(guest: guest, accounts: accounts)).favorites, old)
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
        XCTAssertNil(merged.first { $0.title == "Gym" }?.customTitle)

        let r = RecentSearchesStore.merging([recent("A", minutesAgo: 10), recent("B", minutesAgo: 30)],
                                            with: [recent("C", minutesAgo: 20), recent("A", minutesAgo: 1)] + (0..<12).map { recent("X\($0)", minutesAgo: 100 + Double($0)) })
        XCTAssertEqual(r.count, RecentSearchesStore.maxCount)
        XCTAssertEqual(Array(r.map(\.title).prefix(3)), ["A", "C", "B"], "newest first, one per place")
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
                                          baseDefaults: flags, location: location, clearWidget: { widgetCleared += 1 })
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
                                          baseDefaults: flags, location: location, clearWidget: {})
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

    @MainActor
    func testImportTakesOnlyTheOfferedPlacesOffTheGuestList() throws {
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
        XCTAssertEqual(favorites.favorites.map(\.title), ["Offered"])
        XCTAssertEqual(UserDataVault.guestSnapshot(location: location).favorites, [later])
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
}

// MARK: - kovamaps://home

final class DriveHomeLinkTests: XCTestCase {
    func testOnlyTheWidgetsOwnLinkIsTrusted() throws {
        let suite = "DriveHomeLinkTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertFalse(NavigationWidgetDataStore.isTrustedDriveHome(URL(string: "kovamaps://home")!, defaults: defaults))
        XCTAssertTrue(NavigationWidgetDataStore.ensureLinkToken(in: defaults))
        XCTAssertFalse(NavigationWidgetDataStore.ensureLinkToken(in: defaults), "made once")
        let token = try XCTUnwrap(NavigationWidgetDataStore.linkToken(in: defaults))
        XCTAssertEqual(token.count, 64)

        XCTAssertTrue(NavigationWidgetDataStore.isTrustedDriveHome(URL(string: "kovamaps://home?t=\(token)")!, defaults: defaults))
        XCTAssertFalse(NavigationWidgetDataStore.isTrustedDriveHome(URL(string: "kovamaps://home")!, defaults: defaults))
        let tampered = token.dropLast() + (token.hasSuffix("0") ? "1" : "0")
        XCTAssertFalse(NavigationWidgetDataStore.isTrustedDriveHome(URL(string: "kovamaps://home?t=\(tampered)")!, defaults: defaults))
        XCTAssertFalse(NavigationWidgetDataStore.isTrustedDriveHome(URL(string: "kovamaps://home?t=")!, defaults: defaults))
        XCTAssertFalse(NavigationWidgetDataStore.isTrustedDriveHome(URL(string: "kovamaps://carplay?t=\(token)")!, defaults: defaults))
        XCTAssertFalse(NavigationWidgetDataStore.isTrustedDriveHome(URL(string: "https://home?t=\(token)")!, defaults: defaults))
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
