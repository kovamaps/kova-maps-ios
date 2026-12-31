import AuthenticationServices
import CoreSpotlight
import Security
import Supabase
import UIKit
import XCTest
@testable import Waypoint

/// One person's places never reach the next person on the phone, however the work for the first
/// one is timed: callbacks held open across a sign-out, a switch to another account, an edit
/// arriving through iCloud, a widget timeline already issued.
@MainActor
final class AccountIsolationTests: XCTestCase {
    nonisolated(unsafe) private var flags: UserDefaults!
    nonisolated(unsafe) private var suite: String!

    override func setUp() {
        super.setUp()
        suite = "AccountIsolationTests-\(UUID().uuidString)"
        flags = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        flags.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private let alice = Account(id: "aaaaaaaa-1111-4222-8333-444455556666", provider: .apple)
    private let bob = Account(id: "bbbbbbbb-1111-4222-8333-444455556666", provider: .google)

    private struct Rig {
        let coordinator: SyncCoordinator
        let favorites: FavoritesStore
        let recents: RecentSearchesStore
        let accountStore: AccountStore
        let guest: MemoryKV
        let accounts: MemoryKV
        let location: UserDataLocation
        let feedback: FeedbackQueue
    }

    private func rig(backend: StubBackend, signedIn account: Account?,
                     appleCode: @escaping () async throws -> String = { "apple-code" }) -> Rig {
        let guest = MemoryKV(), accounts = MemoryKV()
        let location = UserDataLocation(guest: guest, accounts: accounts)
        let accountStore = AccountStore(store: MemoryKV())
        if let account { accountStore.signIn(account) }
        let scope = UserDataScope.scope(for: account)
        let favorites = FavoritesStore(location: location, scope: scope, followsAccount: true)
        let recents = RecentSearchesStore(location: location, scope: scope, followsAccount: true)
        let feedback = FeedbackQueue(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("isolation-feedback-\(UUID().uuidString)"))
        let coordinator = SyncCoordinator(favoritesStore: favorites, recentsStore: recents, accountStore: accountStore,
                                          backend: backend, baseDefaults: flags, location: location, clearWidget: {},
                                          clearPlaceData: { true }, clearFeedback: { feedback.purge(accountID: $0) },
                                          appleAuthorizationCode: appleCode)
        return Rig(coordinator: coordinator, favorites: favorites, recents: recents, accountStore: accountStore,
                   guest: guest, accounts: accounts, location: location, feedback: feedback)
    }

    private func settle(_ coordinator: SyncCoordinator) async {
        for _ in 0..<2000 {
            // A call during a pass asks it for one more round: waiting it out first keeps this
            // loop from re-arming it forever.
            if coordinator.isSyncing { await Task.yield(); continue }
            if await coordinator.sync() { return }
            await Task.yield()
        }
        XCTFail("sync never completed: \(coordinator.status)")
    }

    private func waitUntil(_ condition: () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while !condition(), clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition())
    }

    // MARK: - Deletion

    /// Alice deletes her account; before the server answers, she's signed out and Bob signs
    /// in. The late answer deletes Alice's copy on this phone and nothing of Bob's.
    func testALateDeletionReplyLeavesTheNextAccountAlone() async throws {
        let backend = StubBackend()
        let r = rig(backend: backend, signedIn: alice)
        r.favorites.applySynced([favorite("Alice's office")])
        await settle(r.coordinator)
        backend.holdDelete = true
        let deleting = Task { try await r.coordinator.deleteAccount() }
        await waitUntil { backend.deleteStarted }

        // Nothing else may change the account while the deletion is out.
        XCTAssertTrue(r.coordinator.isChangingAccount)
        let signOut = await r.coordinator.signOut()
        XCTAssertEqual(signOut, .busy)
        XCTAssertTrue(r.accountStore.isSignedIn)

        // Something outside the coordinator switches anyway (the session expired, another screen).
        r.coordinator.clearDeviceCopy(of: alice)
        r.accountStore.signIn(bob)
        r.favorites.applySynced([favorite("Bob's gym")])
        backend.releaseDelete()
        try await deleting.value

        XCTAssertEqual(backend.deleted, [alice.id], "the server was asked to delete Alice, by id")
        XCTAssertEqual(r.accountStore.account?.id, bob.id, "Bob is still signed in")
        XCTAssertEqual(r.favorites.favorites.map(\.title), ["Bob's gym"])
        XCTAssertNotNil(r.accounts.data(forKey: UserDataScope.account(bob.id).key(UserDataVault.favoritesKey)))
        XCTAssertNil(r.accounts.data(forKey: UserDataScope.account(alice.id).key(UserDataVault.favoritesKey)))
        XCTAssertFalse(r.coordinator.isChangingAccount)
    }

    func testCollectionsAreScopedAndDeletedOnlyWithTheirOwner() async throws {
        let r = rig(backend: StubBackend(), signedIn: alice)
        let owner = PlaceCollections(scope: .account(alice.id), defaults: flags)
        owner.saveName("Alice")
        for scope in [UserDataScope.guest, .account(bob.id)] {
            let other = PlaceCollections(scope: scope, defaults: flags)
            XCTAssertTrue(other.lists.isEmpty)
            other.saveName("Other")
        }
        r.coordinator.clearDeviceCopy(of: alice)
        owner.saveName("Stale edit")
        let reopened = PlaceCollections(scope: .account(alice.id), defaults: flags)
        XCTAssertEqual(reopened.lists.map(\.name), ["Alice"])
        r.accountStore.signIn(alice)
        try await r.coordinator.deleteAccount()
        XCTAssertTrue(PlaceCollections(scope: .account(alice.id), defaults: flags).lists.isEmpty)
        for scope in [UserDataScope.guest, .account(bob.id)] {
            XCTAssertEqual(PlaceCollections(scope: scope, defaults: flags).lists.map(\.name), ["Other"])
        }
    }

    func testCollectionMembershipAndReopening() throws {
        let store = PlaceCollections(scope: .guest, defaults: flags)
        let address = FavoritePlace(id: UUID(), title: "10 Main St", subtitle: "Queens",
                                    latitude: 40.7, longitude: -73.9, role: .home,
                                    isAddress: true, address: "10 Main St, Queens")
        let saved = FavoritePlace(collectionPlace: SearchViewModel.reopened(address))
        XCTAssertNil(saved.role)
        XCTAssertTrue(saved.isSamePlace(as: address))
        store.saveName("   ")
        store.saveName(" Trip ", including: saved)
        store.saveName("trip")
        store.saveName("Weekend")
        XCTAssertEqual(store.lists.map(\.name), ["Trip", "Weekend"])
        let first = try XCTUnwrap(store.lists.first?.id)
        let second = try XCTUnwrap(store.lists.last?.id)
        store.set(saved, in: second, included: true)
        store.set(FavoritePlace(collectionPlace: SearchViewModel.reopened(saved)), in: second, included: true)
        store.saveName("Trip", id: second)
        XCTAssertEqual(store.lists.last?.name, "Weekend")
        store.saveName("Walk", id: second)
        store.set(saved, in: first, included: false)
        XCTAssertTrue(store.lists[0].places.isEmpty)
        store.delete(first)
        let loaded = PlaceCollections(scope: .guest, defaults: flags)
        XCTAssertEqual(loaded.lists.map(\.name), ["Walk"])
        XCTAssertEqual(loaded.lists.first?.places, [saved])
        XCTAssertEqual(SearchViewModel.reopened(saved).addressLine, address.address)
    }

    func testCollectionSnapshotsKeepBikeDocksAndMatchLikeTheStar() throws {
        let store = PlaceCollections(scope: .guest, defaults: flags)
        // A dock reopens as a dock (no Google lookup), and stays apart from a shop of its name.
        let dock = FavoritePlace(id: UUID(), title: "W 52 St & 6 Ave", subtitle: "Citi Bike",
                                 latitude: 40.7612, longitude: -73.9790, isBikeStation: true)
        let savedDock = FavoritePlace(collectionPlace: SearchViewModel.reopened(dock))
        XCTAssertEqual(savedDock.isBikeStation, true)
        XCTAssertTrue(SearchViewModel.reopened(savedDock).isBikeStation)
        store.saveName("Rides", including: savedDock)
        let rides = try XCTUnwrap(store.lists.first)
        let shop = FavoritePlace(id: UUID(), title: dock.title, subtitle: dock.subtitle,
                                 latitude: dock.latitude, longitude: dock.longitude)
        XCTAssertNil(rides.member(FavoritePlace(collectionPlace: SearchViewModel.reopened(shop))))
        // Saved from a map tap (no subtitle), found again from Search 15 m away: the same entry.
        let tapped = FavoritePlace(id: UUID(), title: "Joe's Pizza", subtitle: "",
                                   latitude: 40.7306, longitude: -73.9894)
        store.set(tapped, in: rides.id, included: true)
        let searched = FavoritePlace(id: UUID(), title: "Joe's Pizza", subtitle: "Pizza restaurant",
                                     latitude: 40.73073, longitude: -73.9894)
        XCTAssertEqual(store.lists.first?.member(searched)?.id, tapped.id)
        store.set(searched, in: rides.id, included: true)
        XCTAssertEqual(store.lists.first?.places.count, 2)
        // Unticking removes the matched entry, not a copy that was never saved.
        let member = try XCTUnwrap(store.lists.first?.member(searched))
        store.set(member, in: rides.id, included: false)
        XCTAssertEqual(store.lists.first?.places.map(\.id), [savedDock.id])
    }

    func testCollectionNamesAreTrimmedAndCapped() {
        let store = PlaceCollections(scope: .guest, defaults: flags)
        let long = "  " + String(repeating: "a", count: 200) + "  "
        XCTAssertTrue(store.validName(long))
        store.saveName(long)
        XCTAssertEqual(store.lists.first?.name.count, PlaceCollections.maxNameLength)
        // The cap counts toward uniqueness: the same first 60 characters is the same name.
        XCTAssertFalse(store.validName(String(repeating: "A", count: 61)))
        XCTAssertEqual(PlaceCollections.cleaned(String(repeating: "b", count: 59) + "  c"),
                       String(repeating: "b", count: 59))
    }

    func testCollectionsNeverOverwriteUnreadableOrNewerData() {
        let key = UserDataScope.guest.key(PlaceCollections.key)
        let stale = PlaceCollections(scope: .guest, defaults: flags)
        let bytes = Data("unreadable".utf8)
        flags.set(bytes, forKey: key)
        stale.saveName("Lost")
        XCTAssertTrue(stale.unavailable)
        let broken = PlaceCollections(scope: .guest, defaults: flags)
        broken.saveName("Lost")
        XCTAssertTrue(broken.unavailable)
        XCTAssertEqual(flags.data(forKey: key), bytes)
    }

    func testDeletionOfTheOpenAccountSignsItOut() async throws {
        let backend = StubBackend()
        let r = rig(backend: backend, signedIn: alice)
        r.favorites.applySynced([favorite("Alice's office")])
        try await r.coordinator.deleteAccount()
        XCTAssertEqual(backend.deleted, [alice.id])
        XCTAssertFalse(r.accountStore.isSignedIn)
        XCTAssertEqual(r.favorites.scope, .guest)
        XCTAssertNil(r.accounts.data(forKey: UserDataScope.account(alice.id).key(UserDataVault.favoritesKey)))
    }

    func testDeletingAnAppleAccountSendsAFreshAppleCode() async throws {
        let backend = StubBackend()
        let r = rig(backend: backend, signedIn: alice)
        try await r.coordinator.deleteAccount()
        XCTAssertEqual(backend.appleCodes, ["apple-code"], "for the server to revoke Kova's Apple tokens")

        let google = StubBackend()
        let g = rig(backend: google, signedIn: bob)
        try await g.coordinator.deleteAccount()
        XCTAssertEqual(google.appleCodes, [nil], "a Google account has nothing to revoke with Apple")
        XCTAssertEqual(google.linkChecks, [bob.id], "asked whether Apple is linked, as the server does")
    }

    /// A Google sign-in whose account also has Sign in with Apple linked: the server asks for an
    /// Apple confirmation, so the app gets one first, like an Apple sign-in.
    func testDeletingAnAccountWithALinkedAppleIDSendsAnAppleCode() async throws {
        let backend = StubBackend()
        backend.linkedApple = true
        let r = rig(backend: backend, signedIn: bob)
        try await r.coordinator.deleteAccount()
        XCTAssertEqual(backend.appleCodes, ["apple-code"])
        XCTAssertFalse(r.accountStore.isSignedIn)
    }

    /// Unknown whether Apple is linked (offline): nothing is deleted and the account stays.
    func testDeletionStopsWhenTheLinkedIdentitiesCantBeRead() async throws {
        let backend = StubBackend()
        backend.linkedApple = nil
        let r = rig(backend: backend, signedIn: bob)
        do {
            try await r.coordinator.deleteAccount()
            XCTFail("the deletion must not go ahead unchecked")
        } catch {}
        XCTAssertEqual(backend.deleted, [])
        XCTAssertTrue(r.accountStore.isSignedIn)
        XCTAssertFalse(r.coordinator.isChangingAccount)
    }

    // MARK: - Clamped writes

    /// The server stamps an earlier time than the one sent (Tower 0027's clamp): the sync
    /// completes, and the merge base records the server's time.
    func testAClampedWriteBecomesTheMergeBaseWithTheServersTime() async throws {
        let backend = StubBackend()
        let stamped = Date(timeIntervalSince1970: 1_800_000_000)
        backend.stampsAt = stamped
        let r = rig(backend: backend, signedIn: alice)
        r.favorites.applySynced([favorite("Alice's office")])
        let synced = await r.coordinator.sync()
        XCTAssertTrue(synced)
        XCTAssertEqual(backend.pushes, 1, "acknowledged once, not pushed again as a conflict")
        let data = try XCTUnwrap(flags.data(forKey: UserDataVault.syncBaseKey(for: alice.id)))
        let base = try JSONDecoder().decode(SyncSnapshot.self, from: data)
        XCTAssertEqual(base.updatedAt, stamped)
        XCTAssertEqual(base.favorites.map(\.title), ["Alice's office"])
        XCTAssertFalse(r.coordinator.hasUnsyncedChanges(for: alice))
    }

    // MARK: - Queued feedback

    private func queueFeedback(_ r: Rig) throws -> (alice: FeedbackReport, guest: FeedbackReport) {
        var alice = FeedbackReport(kind: .bug, message: "Alice's", screenshot: Data([1, 2, 3]))
        alice.accountID = self.alice.id
        let guest = FeedbackReport(kind: .bug, message: "signed out")
        try r.feedback.enqueue(alice)
        try r.feedback.enqueue(guest)
        return (alice, guest)
    }

    func testSignOutDeletesTheFeedbackItQueued() async throws {
        let r = rig(backend: StubBackend(), signedIn: alice)
        await settle(r.coordinator)
        let queued = try queueFeedback(r)
        let outcome = await r.coordinator.signOut()
        XCTAssertEqual(outcome, .signedOut)
        XCTAssertEqual(r.feedback.pending().map(\.id), [queued.guest.id], "Alice's report and its screenshot are gone")
    }

    func testHeldPlacesDontHoldQueuedFeedback() throws {
        let r = rig(backend: StubBackend(), signedIn: alice)
        let queued = try queueFeedback(r)
        r.coordinator.clearDeviceCopy(of: alice, keepingPlaces: true)
        XCTAssertEqual(r.feedback.pending().map(\.id), [queued.guest.id])
    }

    func testDeletingTheAccountDeletesTheFeedbackItQueued() async throws {
        let r = rig(backend: StubBackend(), signedIn: alice)
        let queued = try queueFeedback(r)
        try await r.coordinator.deleteAccount()
        XCTAssertEqual(r.feedback.pending().map(\.id), [queued.guest.id])
    }

    // MARK: - Parked car

    private func pinKey(_ account: Account) -> String {
        UserDataScope.account(account.id).key(UserDataVault.parkedCarKey)
    }

    /// Alice parks, then signs out: her pin leaves the phone, and the guest (or Bob, next) never
    /// sees it.
    func testSignOutTakesTheParkedCarWithIt() async {
        let backend = StubBackend()
        let r = rig(backend: backend, signedIn: alice)
        await settle(r.coordinator)
        let parking = ParkedCarStore(store: r.accounts, scope: .account(alice.id), followsAccount: true)
        parking.park(at: .init(latitude: 40.75, longitude: -73.99))
        XCTAssertNotNil(r.accounts.data(forKey: pinKey(alice)))
        let outcome = await r.coordinator.signOut()
        XCTAssertEqual(outcome, .signedOut)
        XCTAssertNil(r.accounts.data(forKey: pinKey(alice)), "Alice's pin is gone from this phone")
        XCTAssertEqual(parking.scope, .guest)
        XCTAssertNil(parking.parkedCar, "the guest sees no pin")
        r.accountStore.signIn(bob)
        XCTAssertEqual(parking.scope, .account(bob.id))
        XCTAssertNil(parking.parkedCar, "nor does Bob")
    }

    /// Places held over a sign-out (never synced) stay; the pin still goes.
    func testHeldPlacesDontHoldTheParkedCar() {
        let r = rig(backend: StubBackend(), signedIn: alice)
        r.favorites.applySynced([favorite("Alice's office")])
        let parking = ParkedCarStore(store: r.accounts, scope: .account(alice.id), followsAccount: true)
        parking.park(at: .init(latitude: 40.75, longitude: -73.99))
        r.coordinator.clearDeviceCopy(of: alice, keepingPlaces: true)
        XCTAssertNotNil(r.accounts.data(forKey: UserDataScope.account(alice.id).key(UserDataVault.favoritesKey)), "places held")
        XCTAssertNil(r.accounts.data(forKey: pinKey(alice)), "the pin isn't")
        XCTAssertNil(parking.parkedCar)
    }

    func testDeletingTheAccountDeletesItsParkedCar() async throws {
        let r = rig(backend: StubBackend(), signedIn: alice)
        let parking = ParkedCarStore(store: r.accounts, scope: .account(alice.id), followsAccount: true)
        parking.park(at: .init(latitude: 40.75, longitude: -73.99))
        try await r.coordinator.deleteAccount()
        XCTAssertNil(r.accounts.data(forKey: pinKey(alice)))
        XCTAssertNil(parking.parkedCar)
    }

    /// Deleting Alice while Bob is open (a late reply) takes Alice's pin, not Bob's.
    func testClearingAnAccountLeavesTheOthersParkedCar() {
        let accounts = MemoryKV()
        let location = UserDataLocation(guest: MemoryKV(), accounts: accounts)
        let alicePin = ParkedCarStore(store: accounts, scope: .account(alice.id), followsAccount: false)
        alicePin.park(at: .init(latitude: 40.75, longitude: -73.99))
        let bobPin = ParkedCarStore(store: accounts, scope: .account(bob.id), followsAccount: false)
        bobPin.park(at: .init(latitude: 51.5, longitude: -0.12))
        UserDataVault.clearAccount(alice.id, location: location, flags: flags)
        XCTAssertNil(accounts.data(forKey: pinKey(alice)))
        XCTAssertNotNil(accounts.data(forKey: pinKey(bob)))
    }

    // MARK: - The SDK's session

    /// Sign-out removes the session before the change is announced: whatever the announcement
    /// sets off (a Tower fetch, a proxy call) finds no session to go out with.
    func testSignOutDropsTheSessionBeforeAnnouncingTheChange() async {
        let backend = StubBackend()
        let r = rig(backend: backend, signedIn: alice)
        await settle(r.coordinator)
        backend.sessionOwner = alice.id
        let announced = Box<[String?]>([])
        let observer = NotificationCenter.default.addObserver(forName: UserDataScope.didChange, object: nil, queue: nil) { _ in
            announced.value.append(backend.sessionOwner)
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let outcome = await r.coordinator.signOut()
        XCTAssertEqual(outcome, .signedOut)
        XCTAssertEqual(announced.value, [nil], "the session was already gone when the change was announced")
        XCTAssertTrue(backend.events.contains("signOut"))
    }

    /// The same, end to end with the real backend: a Tower fetch started by the announcement goes
    /// with the public key, never Alice's token.
    func testAFetchStartedByTheSignOutGoesSignedOut() async throws {
        let seen = RequestLog()
        StubbedURLProtocol.handler = { request in
            seen.append(request)
            return (200, Data("[]".utf8))
        }
        defer { StubbedURLProtocol.handler = nil }
        let opened = AccountIDBox(alice.id)
        let connection = SyncWritePathTests.connection(sessionFor: alice.id)
        let backend = SupabaseBackend(connection: connection, appAccountID: { opened.id })
        let guest = MemoryKV(), accounts = MemoryKV()
        let location = UserDataLocation(guest: guest, accounts: accounts)
        let accountStore = AccountStore(store: MemoryKV())
        accountStore.signIn(alice)
        let favorites = FavoritesStore(location: location, scope: .account(alice.id), followsAccount: true)
        let recents = RecentSearchesStore(location: location, scope: .account(alice.id), followsAccount: true)
        let coordinator = SyncCoordinator(favoritesStore: favorites, recentsStore: recents, accountStore: accountStore,
                                          backend: backend, baseDefaults: flags, location: location, clearWidget: {},
                                          appleAuthorizationCode: { "apple-code" })
        let fetch = Box<Task<Data, Error>?>(nil)
        let observer = NotificationCenter.default.addObserver(forName: UserDataScope.didChange, object: nil, queue: nil) { _ in
            // What the app's Tower refresh does on an account change.
            opened.id = nil
            fetch.value = Task { try await backend.appMessagesData() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let outcome = await coordinator.signOut()
        XCTAssertEqual(outcome, .signedOut)
        _ = try await XCTUnwrap(fetch.value).value
        let messages = try XCTUnwrap(seen.all.last { $0.url?.path == "/rest/v1/app_messages" })
        XCTAssertEqual(messages.value(forHTTPHeaderField: "Authorization"), "Bearer anon-key")
        XCTAssertNil(connection.client.auth.currentSession)
    }

    /// Signed out (or deleted) from another device: the next sync signs this phone out too,
    /// instead of failing forever while still showing the account.
    func testASessionEndedElsewhereSignsThePhoneOut() async {
        let backend = StubBackend()
        let r = rig(backend: backend, signedIn: alice)
        r.favorites.applySynced([favorite("Alice's office")])
        await settle(r.coordinator)
        backend.sessionState = .ended
        let synced = await r.coordinator.sync()
        XCTAssertFalse(synced)
        XCTAssertFalse(r.accountStore.isSignedIn)
        XCTAssertEqual(r.favorites.scope, .guest)
        XCTAssertNil(r.accounts.data(forKey: UserDataScope.account(alice.id).key(UserDataVault.favoritesKey)))
        XCTAssertEqual(r.coordinator.status, .error(SyncCoordinator.sessionEndedMessage))
        XCTAssertEqual(backend.server.favorites.map(\.title), ["Alice's office"], "the server keeps them for the next sign-in")

        // Offline is not "ended": nothing is cleared.
        let offline = StubBackend()
        let o = rig(backend: offline, signedIn: bob)
        await settle(o.coordinator)
        offline.sessionState = .unknown
        _ = await o.coordinator.sync()
        XCTAssertTrue(o.accountStore.isSignedIn)
    }

    /// Places that never reached the server aren't lost to a session that ended elsewhere: the
    /// phone signs out, and they come back (and sync) with the account's next sign-in.
    func testASessionEndedElsewhereHoldsUnsyncedPlaces() async {
        let backend = StubBackend()
        let r = rig(backend: backend, signedIn: alice)
        r.favorites.applySynced([favorite("Synced")])
        await settle(r.coordinator)
        r.favorites.onChange = nil
        r.favorites.applySynced(r.favorites.favorites + [favorite("Not synced yet")])
        backend.sessionState = .ended
        _ = await r.coordinator.sync()
        XCTAssertFalse(r.accountStore.isSignedIn)
        XCTAssertEqual(r.favorites.scope, .guest)
        XCTAssertTrue(r.favorites.favorites.isEmpty, "the guest list never shows them")
        XCTAssertEqual(r.coordinator.status, .error(SyncCoordinator.sessionEndedHoldingMessage))
        XCTAssertNotNil(r.accounts.data(forKey: UserDataScope.account(alice.id).key(UserDataVault.favoritesKey)), "held")

        backend.sessionState = .current
        r.accountStore.signIn(alice)
        r.favorites.onChange = nil
        XCTAssertEqual(Set(r.favorites.favorites.map(\.title)), ["Synced", "Not synced yet"])
        await settle(r.coordinator)
        XCTAssertEqual(Set(backend.server.favorites.map(\.title)), ["Synced", "Not synced yet"])
        r.accountStore.signOut()
    }

    /// An edit made after sign-out's last check, while the session is being removed, can no
    /// longer reach the server: it's held for the next sign-in, not deleted.
    func testAnEditDuringSignOutIsHeldNotLost() async {
        let backend = StubBackend()
        let r = rig(backend: backend, signedIn: alice)
        r.favorites.applySynced([favorite("Synced")])
        await settle(r.coordinator)
        backend.holdSignOut = true
        let signingOut = Task { await r.coordinator.signOut() }
        await waitUntil { backend.signOutStarted }
        guard backend.signOutStarted else { signingOut.cancel(); return }
        r.favorites.onChange = nil
        r.favorites.applySynced(r.favorites.favorites + [favorite("Saved during sign-out")])
        backend.releaseSignOut()
        let outcome = await signingOut.value
        XCTAssertEqual(outcome, .signedOut)
        XCTAssertFalse(r.accountStore.isSignedIn)
        let held = r.accounts.data(forKey: UserDataScope.account(alice.id).key(UserDataVault.favoritesKey))
            .flatMap { try? JSONDecoder().decode([FavoritePlace].self, from: $0) }
        XCTAssertEqual(Set(held?.map(\.title) ?? []), ["Synced", "Saved during sign-out"])

        // Nothing raced: the copy goes, as before.
        let quiet = StubBackend()
        let q = rig(backend: quiet, signedIn: bob)
        q.favorites.applySynced([favorite("Bob's")])
        await settle(q.coordinator)
        _ = await q.coordinator.signOut()
        XCTAssertNil(q.accounts.data(forKey: UserDataScope.account(bob.id).key(UserDataVault.favoritesKey)))
    }

    /// Backing out of Apple's confirmation cancels the deletion without an error.
    func testCancellingAppleConfirmationLeavesNoError() async {
        let backend = StubBackend()
        let r = rig(backend: backend, signedIn: alice, appleCode: { throw ASAuthorizationError(.canceled) })
        await settle(r.coordinator)
        do {
            try await r.coordinator.deleteAccount()
            XCTFail("cancelled")
        } catch {}
        XCTAssertEqual(r.coordinator.status, .idle)
        XCTAssertTrue(backend.deleted.isEmpty)
        XCTAssertTrue(r.accountStore.isSignedIn)
    }

    /// Deleting the account that was signed in at the upgrade deletes the old list it was offered.
    func testDeletingTheUpgradeAccountDeletesItsQuarantine() async throws {
        flags.set(encode(SyncSnapshot(favorites: [favorite("Old")], recents: [], updatedAt: Date())), forKey: UserDataVault.legacyQuarantineKey)
        flags.set(Date(), forKey: UserDataVault.legacyQuarantinedAtKey)
        flags.set(alice.id, forKey: UserDataVault.legacyOwnerKey)
        let r = rig(backend: StubBackend(), signedIn: alice)
        XCTAssertNotNil(r.coordinator.legacyPlaces)
        try await r.coordinator.deleteAccount()
        XCTAssertNil(flags.data(forKey: UserDataVault.legacyQuarantineKey))
    }

    /// Held places wait 30 days for their account, then go; the open account's are never swept.
    func testHeldPlacesExpireAfterThirtyDays() async {
        let backend = StubBackend()
        let r = rig(backend: backend, signedIn: alice)
        r.favorites.applySynced([favorite("Synced")])
        await settle(r.coordinator)
        r.favorites.onChange = nil
        r.favorites.applySynced(r.favorites.favorites + [favorite("Not synced yet")])
        backend.sessionState = .ended
        _ = await r.coordinator.sync()
        let key = UserDataScope.account(alice.id).key(UserDataVault.favoritesKey)
        XCTAssertNotNil(r.accounts.data(forKey: key))
        XCTAssertNotNil(UserDataVault.heldAccounts(flags: flags)[alice.id])

        r.coordinator.sweepExpired(now: Date().addingTimeInterval(29 * 24 * 3600))
        XCTAssertNotNil(r.accounts.data(forKey: key), "still within 30 days")
        r.coordinator.sweepExpired(now: Date().addingTimeInterval(31 * 24 * 3600))
        XCTAssertNil(r.accounts.data(forKey: key), "expired: deleted")
        XCTAssertNil(UserDataVault.heldAccounts(flags: flags)[alice.id])
    }

    /// Consent to discard covers the places as they were when the person confirmed; an edit
    /// made while the session is being removed is held, not erased with them.
    func testAConfirmedDiscardStillHoldsLaterEdits() async {
        let backend = StubBackend()
        let r = rig(backend: backend, signedIn: alice)
        r.favorites.applySynced([favorite("Synced")])
        await settle(r.coordinator)
        backend.failPush = true
        r.favorites.onChange = nil
        r.favorites.applySynced(r.favorites.favorites + [favorite("Unsynced, discarded")])
        let first = await r.coordinator.signOut()
        XCTAssertEqual(first, .wouldDiscardUnsynced)

        backend.holdSignOut = true
        let signingOut = Task { await r.coordinator.signOut(discardingUnsynced: true) }
        await waitUntil { backend.signOutStarted }
        r.favorites.applySynced(r.favorites.favorites + [favorite("Saved after confirming")])
        backend.releaseSignOut()
        _ = await signingOut.value
        let held = r.accounts.data(forKey: UserDataScope.account(alice.id).key(UserDataVault.favoritesKey))
            .flatMap { try? JSONDecoder().decode([FavoritePlace].self, from: $0) }
        XCTAssertTrue(held?.contains { $0.title == "Saved after confirming" } ?? false, "held, not erased")
    }

    /// With Tower's sync switch off, an ended session still signs the phone out.
    func testAnEndedSessionIsNoticedWithSyncSwitchedOff() async {
        let backend = StubBackend()
        let r = rig(backend: backend, signedIn: alice)
        await settle(r.coordinator)
        var off = RemoteConfig.normal
        off.features.sync = false
        RemoteFlags.set(off)
        defer { RemoteFlags.set(.normal) }
        backend.sessionState = .ended
        _ = await r.coordinator.sync()
        XCTAssertFalse(r.accountStore.isSignedIn)
    }

    /// One empty read isn't an ending: asked again a moment later, the session is there.
    func testOneEmptyReadIsNotAnEnding() async {
        let backend = StubBackend()
        let r = rig(backend: backend, signedIn: alice)
        await settle(r.coordinator)
        backend.sessionStates = [.ended, .current]
        _ = await r.coordinator.sync()
        XCTAssertTrue(r.accountStore.isSignedIn)
    }

    func testUnlockBeforeLaunchReconciliationCompletesIsRetried() async {
        let backend = StubBackend()
        backend.reconcileResults = [false, true]
        let r = rig(backend: backend, signedIn: alice)
        // The MainActor has not yielded to the initial reconciliation task yet.
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        let calls = { backend.events.filter { $0.hasPrefix("endSessionNotOwned") }.count }
        await waitUntil { calls() == 2 && !r.coordinator.reconcileUnsettled }
        XCTAssertEqual(calls(), 2)
        XCTAssertFalse(r.coordinator.reconcileUnsettled)
    }

    /// A launch check that couldn't settle (the keychain unreadable) runs again when the
    /// keychain becomes readable and on returning to the foreground, until it settles.
    func testAnUnsettledLaunchCheckRunsAgain() async {
        let backend = StubBackend()
        backend.reconcileResults = [false, false]
        let r = rig(backend: backend, signedIn: alice)
        let calls = { backend.events.filter { $0.hasPrefix("endSessionNotOwned") }.count }
        await waitUntil { calls() == 1 && r.coordinator.reconcileUnsettled }

        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        await waitUntil { calls() == 2 && !r.coordinator.isChangingAccount }
        XCTAssertTrue(r.coordinator.reconcileUnsettled, "still couldn't settle")

        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        await waitUntil { calls() == 3 && !r.coordinator.reconcileUnsettled && !r.coordinator.isChangingAccount }
        XCTAssertEqual(backend.events.filter { $0.hasPrefix("endSessionNotOwned") }.last, "endSessionNotOwned(\(alice.id))",
                       "for the account open now")

        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(calls(), 3, "settled: not run again")
    }

    /// At launch a leftover session (a reinstall, a sign-out that never reached the SDK) is
    /// dropped unless it's the open account's.
    func testLaunchDropsASessionThatIsntTheOpenAccounts() async {
        let backend = StubBackend()
        backend.sessionOwner = alice.id
        _ = rig(backend: backend, signedIn: nil)
        await waitUntil { backend.events.contains("endSessionNotOwned(nil)") }
        XCTAssertNil(backend.sessionOwner)

        let kept = StubBackend()
        kept.sessionOwner = bob.id
        let r = rig(backend: kept, signedIn: bob)
        await waitUntil { kept.events.contains("endSessionNotOwned(\(bob.id))") }
        XCTAssertEqual(kept.sessionOwner, bob.id)
        await settle(r.coordinator)
    }

    // MARK: - Sync

    /// A push that loses the race applies nothing here, so the retry doesn't read a place the
    /// other device deleted meanwhile as an addition made on this phone.
    func testALostPushDoesNotBringBackAPlaceDeletedElsewhere() async throws {
        let backend = StubBackend()
        let mine = favorite("Mine")
        let r = rig(backend: backend, signedIn: alice)
        r.favorites.applySynced([mine])
        await settle(r.coordinator)
        // The iPad adds a place; this phone adds one too and syncs.
        let fromIPad = favorite("Added on the iPad")
        backend.server.favorites.append(fromIPad)
        backend.revision = (backend.revision ?? 0) + 1
        let fromPhone = favorite("Added on this phone")
        r.favorites.applySynced([mine, fromPhone])
        // Between this phone's pull and push, the iPad deletes its place again.
        // `@Sendable`: the backend runs it off the main actor, so it mustn't inherit the test's.
        let deletedOnIPad = fromIPad.id
        backend.interfere = { @Sendable in
            backend.server.favorites.removeAll { $0.id == deletedOnIPad }
            backend.revision = (backend.revision ?? 0) + 1
        }
        await settle(r.coordinator)
        XCTAssertEqual(Set(backend.server.favorites.map(\.title)), ["Mine", "Added on this phone"])
        XCTAssertEqual(Set(r.favorites.favorites.map(\.title)), ["Mine", "Added on this phone"])
    }

    /// The merge is applied only after the server took it, and an edit made while the push was
    /// out survives and goes up next.
    func testAnEditDuringAPushIsKeptAndPushed() async throws {
        let backend = StubBackend()
        let mine = favorite("Mine")
        let r = rig(backend: backend, signedIn: alice)
        r.favorites.applySynced([mine])
        await settle(r.coordinator)
        backend.server.favorites.append(favorite("From the iPad"))
        backend.revision = (backend.revision ?? 0) + 1
        r.favorites.applySynced([mine, favorite("Phone 1")])
        backend.holdPush = true
        backend.pushStarted = false
        let pass = Task { await r.coordinator.sync() }
        await waitUntil { backend.pushStarted }
        XCTAssertFalse(r.favorites.favorites.contains { $0.title == "From the iPad" }, "not applied before the server accepts it")
        r.favorites.applySynced(r.favorites.favorites + [favorite("Phone 2, during the push")])
        backend.holdPush = false
        backend.releasePush()
        _ = await pass.value
        await settle(r.coordinator)
        let expected: Set = ["Mine", "From the iPad", "Phone 1", "Phone 2, during the push"]
        XCTAssertEqual(Set(r.favorites.favorites.map(\.title)), expected)
        XCTAssertEqual(Set(backend.server.favorites.map(\.title)), expected)
    }

    /// Every write moves the revision on, even from a phone whose clock runs behind the server's.
    func testAWriteIsAlwaysAfterTheRevisionItReplaces() async {
        let backend = StubBackend()
        let r = rig(backend: backend, signedIn: alice)
        await settle(r.coordinator)
        backend.server.updatedAt = Date().addingTimeInterval(3600)
        backend.revision = (backend.revision ?? 0) + 1
        r.favorites.applySynced([favorite("New")])
        await settle(r.coordinator)
        let written = try? XCTUnwrap(backend.pushed.last)
        XCTAssertGreaterThan(written?.updatedAt ?? .distantPast, Date().addingTimeInterval(3600 - 1))
        let revision = Date(timeIntervalSince1970: 1_000)
        XCTAssertGreaterThan(SyncCoordinator.writeTime(after: revision, now: revision), revision)
        XCTAssertEqual(SyncCoordinator.writeTime(after: revision, now: revision.addingTimeInterval(5)), revision.addingTimeInterval(5))
    }

    // MARK: - Guest import

    /// With a server, imported guest places leave the guest list only once the server holds
    /// them: a recent the account's ten newer ones push out stays, and a guest place edited on
    /// another device (iCloud) after the import stays as edited.
    func testGuestPlacesLeaveOnlyWhenTheAccountReallyKeptThem() async throws {
        let backend = StubBackend()
        // The account already has ten newer recents on the server.
        backend.server.recents = (0..<RecentSearchesStore.maxCount).map { recent("Server \($0)", minutesAgo: Double($0)) }
        backend.revision = 1
        let r = rig(backend: backend, signedIn: nil)
        let bakery = favorite("Bakery"), park = favorite("Park")
        let oldRecent = recent("Old search", minutesAgo: 600)
        r.guest.set(encode([bakery, park]), forKey: guestKey(UserDataVault.favoritesKey))
        r.guest.set(encode([oldRecent]), forKey: guestKey(UserDataVault.recentsKey))
        r.favorites.onChange = nil
        r.recents.onChange = nil
        r.accountStore.signIn(alice)
        r.coordinator.offerGuestImport(UserDataVault.guestSnapshot(location: r.location))
        backend.holdPush = true
        backend.pushStarted = false
        r.coordinator.importGuestData()
        XCTAssertEqual(UserDataVault.guestSnapshot(location: r.location).favorites, [bakery, park], "nothing removed before the server has them")
        await waitUntil { backend.pushStarted }
        // Renamed on the iPad through iCloud while the push is out.
        var renamed = bakery
        renamed.customTitle = "Best bakery"
        r.guest.set(encode([renamed, park]), forKey: guestKey(UserDataVault.favoritesKey))
        backend.holdPush = false
        backend.releasePush()
        await waitUntil { backend.pushes > 0 }
        await settle(r.coordinator)

        XCTAssertEqual(Set(backend.server.favorites.map(\.title)), ["Bakery", "Park"])
        XCTAssertFalse(backend.server.recents.contains { $0.title == "Old search" }, "ten newer recents: it didn't fit")
        let left = UserDataVault.guestSnapshot(location: r.location)
        XCTAssertEqual(left.favorites, [renamed], "edited after the import: the edit stays a guest place")
        XCTAssertEqual(left.recents, [oldRecent], "not kept by the account: still a guest place")
        r.accountStore.signOut()
    }

    /// A guest copy the import skipped as the same place by the strict rule (40 m away, renamed,
    /// with an emoji the account's lacks) gives the account's copy its missing details and comes
    /// off the guest list once the server holds it, so the import isn't offered again at the
    /// next sign-in. A guest recent of a place the account visited later goes the same way. A
    /// skipped copy whose own emoji conflicts with the account's stays, so its emoji isn't lost.
    func testASkippedGuestCopyIsNotOfferedAgain() async throws {
        let backend = StubBackend()
        let accountCafe = FavoritePlace(id: UUID(), title: "Cafe", subtitle: "Gate St", latitude: 40.75000, longitude: -73.98000)
        var guestCafe = FavoritePlace(id: UUID(), title: "Cafe", subtitle: "Gate St", latitude: 40.75036, longitude: -73.98000)
        guestCafe.customTitle = "Gate 40"
        guestCafe.emoji = "☕️"
        var accountGym = FavoritePlace(id: UUID(), title: "Gym", subtitle: "Oak St", latitude: 40.76000, longitude: -73.98000)
        accountGym.emoji = "🏋️"
        var guestGym = FavoritePlace(id: UUID(), title: "Gym", subtitle: "Oak St", latitude: 40.76000, longitude: -73.98000)
        guestGym.emoji = "💪"
        let accountVisit = RecentSearch(id: UUID(), title: "Cafe", subtitle: "Gate St", latitude: 40.75000, longitude: -73.98000,
                                        date: Date())
        let guestVisit = RecentSearch(id: UUID(), title: "Cafe", subtitle: "Gate St", latitude: 40.75036, longitude: -73.98000,
                                      date: Date().addingTimeInterval(-3600))
        backend.server.favorites = [accountCafe, accountGym]
        backend.server.recents = [accountVisit]
        backend.revision = 1
        let r = rig(backend: backend, signedIn: nil)
        r.guest.set(encode([guestCafe, guestGym]), forKey: guestKey(UserDataVault.favoritesKey))
        r.guest.set(encode([guestVisit]), forKey: guestKey(UserDataVault.recentsKey))
        r.favorites.onChange = nil
        r.recents.onChange = nil
        r.accountStore.signIn(alice)
        await settle(r.coordinator)
        r.coordinator.offerGuestImport(UserDataVault.guestSnapshot(location: r.location))
        XCTAssertEqual(r.coordinator.pendingGuestImport, .init(favorites: 2, recents: 1))
        r.coordinator.importGuestData()
        await waitUntil { backend.pushes > 0 }
        await settle(r.coordinator)

        XCTAssertEqual(backend.server.favorites.map(\.id), [accountCafe.id, accountGym.id], "skipped, not added twice")
        XCTAssertEqual(backend.server.favorites.first?.customTitle, "Gate 40", "a detail the account's copy lacked")
        XCTAssertEqual(backend.server.favorites.first?.emoji, "☕️")
        XCTAssertEqual(backend.server.favorites.last?.emoji, "🏋️", "the account's own value wins")
        XCTAssertEqual(backend.server.recents.map(\.id), [accountVisit.id], "the newer visit stays")
        let left = UserDataVault.guestSnapshot(location: r.location)
        XCTAssertEqual(left.favorites, [guestGym], "the cafe is held by the account; the gym's own emoji isn't")
        XCTAssertTrue(left.recents.isEmpty)
        XCTAssertEqual(r.coordinator.pendingGuestConflict, .init(favorites: [guestGym], accountNames: [accountGym.displayTitle], spots: [:]),
                       "the gym is offered as a choice")
        r.coordinator.declineGuestConflict()
        // The next sign-in offers what is left on the guest list: only the gym.
        r.coordinator.offerGuestImport(left)
        XCTAssertEqual(r.coordinator.pendingGuestImport, .init(favorites: 1, recents: 0), "the cafe isn't offered again")
        r.accountStore.signOut()
    }

    /// A guest favorite the account holds under another name is offered as a choice after the
    /// import, and either choice ends the loop: "Use This Phone's Version" renames the account's
    /// copy on the server, then takes the guest copy off; "Keep Account Version" takes it off and
    /// changes nothing on the server.
    func testAConflictingGuestFavoriteEndsWithEitherChoice() async throws {
        for useGuest in [true, false] {
            let backend = StubBackend()
            var accountCafe = FavoritePlace(id: UUID(), title: "Cafe", subtitle: "Gate St", latitude: 40.75, longitude: -73.98)
            accountCafe.customTitle = "Work coffee"
            var guestCafe = FavoritePlace(id: UUID(), title: "Cafe", subtitle: "Gate St", latitude: 40.75, longitude: -73.98)
            guestCafe.customTitle = "Mom's coffee"
            backend.server.favorites = [accountCafe]
            backend.revision = 1
            let r = rig(backend: backend, signedIn: nil)
            r.guest.set(encode([guestCafe]), forKey: guestKey(UserDataVault.favoritesKey))
            r.favorites.onChange = nil
            r.recents.onChange = nil
            r.accountStore.signIn(alice)
            await settle(r.coordinator)
            r.coordinator.offerGuestImport(UserDataVault.guestSnapshot(location: r.location))
            r.coordinator.importGuestData()
            await waitUntil { r.coordinator.pendingGuestConflict != nil }
            XCTAssertEqual(r.coordinator.pendingGuestConflict, .init(favorites: [guestCafe], accountNames: ["Work coffee"], spots: [:]))
            XCTAssertEqual(ProfileSheet.guestConflictMessage(r.coordinator.pendingGuestConflict),
                           "\u{201C}Mom's coffee\u{201D} is already in your account as \u{201C}Work coffee\u{201D}.")
            XCTAssertEqual(UserDataVault.guestSnapshot(location: r.location).favorites, [guestCafe], "kept until chosen")

            let pushes = backend.pushes
            if useGuest {
                r.coordinator.useGuestVersion()
                await waitUntil { backend.pushes > pushes }
                await settle(r.coordinator)
                XCTAssertEqual(backend.server.favorites.map(\.customTitle), ["Mom's coffee"], "the account's copy takes the name")
                XCTAssertEqual(backend.server.favorites.map(\.id), [accountCafe.id], "nothing added")
            } else {
                r.coordinator.keepAccountVersion()
                await settle(r.coordinator)
                XCTAssertEqual(backend.server.favorites.map(\.customTitle), ["Work coffee"], "the account's copy is unchanged")
            }
            XCTAssertNil(r.coordinator.pendingGuestConflict)
            XCTAssertTrue(UserDataVault.guestSnapshot(location: r.location).favorites.isEmpty,
                          "either way the guest copy comes off, so the offer doesn't return")
            r.accountStore.signOut()
        }
    }

    /// "Use This Phone's Version" tapped while a sync pass is out with the server: that pass read
    /// the lists before the choice, so what it agrees on still has the account's name. It must not
    /// answer for the choice (bringing the prompt back and leaving the guest copy); the pass after
    /// it, which carries the new name, does.
    func testUsingThePhonesVersionDuringASyncIsNotUndoneByThatSync() async throws {
        let backend = StubBackend()
        var accountCafe = FavoritePlace(id: UUID(), title: "Cafe", subtitle: "Gate St", latitude: 40.75, longitude: -73.98)
        accountCafe.customTitle = "Work coffee"
        var guestCafe = FavoritePlace(id: UUID(), title: "Cafe", subtitle: "Gate St", latitude: 40.75, longitude: -73.98)
        guestCafe.customTitle = "Mom's coffee"
        backend.server.favorites = [accountCafe]
        backend.revision = 1
        let r = rig(backend: backend, signedIn: nil)
        r.guest.set(encode([guestCafe]), forKey: guestKey(UserDataVault.favoritesKey))
        r.favorites.onChange = nil
        r.recents.onChange = nil
        r.accountStore.signIn(alice)
        await settle(r.coordinator)
        r.coordinator.offerGuestImport(UserDataVault.guestSnapshot(location: r.location))
        r.coordinator.importGuestData()
        await waitUntil { r.coordinator.pendingGuestConflict != nil }
        await settle(r.coordinator)

        // A pass with something to push reads the lists, then waits on the server.
        r.favorites.importFavorites([favorite("Gym")])
        backend.pushStarted = false
        backend.holdPush = true
        let pass = Task { await r.coordinator.sync() }
        await waitUntil { backend.pushStarted }
        r.coordinator.useGuestVersion()
        backend.holdPush = false
        backend.releasePush()
        _ = await pass.value
        await settle(r.coordinator)

        XCTAssertNil(r.coordinator.pendingGuestConflict, "the pass that read the lists before the choice doesn't bring it back")
        XCTAssertTrue(UserDataVault.guestSnapshot(location: r.location).favorites.isEmpty,
                      "the pass after it takes the guest copy off")
        XCTAssertEqual(backend.server.favorites.first { $0.id == accountCafe.id }?.customTitle, "Mom's coffee")
        r.accountStore.signOut()
    }

    /// A guest address the import skipped as renamed at one spot (the geocoder's other name for
    /// the account's address) is offered as a choice, not again at every sign-in, and either
    /// choice ends it: "Use This Phone's Version" shows the account's copy under the guest copy's
    /// name, "Keep Account Version" changes nothing. Either way the guest copy comes off.
    func testARenamedAddressAtOneSpotEndsWithEitherChoice() async throws {
        let full = "100 Main St, Springfield, IL 62701"
        for useGuest in [true, false] {
            let backend = StubBackend()
            let accountHome = FavoritePlace(id: UUID(), title: "100 Main St", subtitle: "", latitude: 40.75360,
                                            longitude: -73.98380, isAddress: true, address: full)
            var guestHome = FavoritePlace(id: UUID(), title: "100 Main Street", subtitle: "", latitude: 40.75362,
                                          longitude: -73.98381, isAddress: true, address: full)
            guestHome.emoji = "🏡"
            backend.server.favorites = [accountHome]
            backend.revision = 1
            let r = rig(backend: backend, signedIn: nil)
            r.guest.set(encode([guestHome]), forKey: guestKey(UserDataVault.favoritesKey))
            r.favorites.onChange = nil
            r.recents.onChange = nil
            r.accountStore.signIn(alice)
            await settle(r.coordinator)
            r.coordinator.offerGuestImport(UserDataVault.guestSnapshot(location: r.location))
            r.coordinator.importGuestData()
            await waitUntil { r.coordinator.pendingGuestConflict != nil }
            XCTAssertEqual(r.coordinator.pendingGuestConflict, .init(favorites: [guestHome], accountNames: ["100 Main St"],
                                                                         spots: [guestHome.id: accountHome.id]))
            XCTAssertEqual(backend.server.favorites.map(\.id), [accountHome.id], "skipped, not added twice")

            if useGuest {
                let pushes = backend.pushes
                r.coordinator.useGuestVersion()
                await waitUntil { backend.pushes > pushes }
                await settle(r.coordinator)
                XCTAssertEqual(backend.server.favorites.map(\.id), [accountHome.id], "nothing added")
                XCTAssertEqual(backend.server.favorites.map(\.displayTitle), ["100 Main Street"])
                XCTAssertEqual(backend.server.favorites.map(\.emoji), ["🏡"])
            } else {
                r.coordinator.keepAccountVersion()
                await settle(r.coordinator)
                XCTAssertEqual(backend.server.favorites, [accountHome], "the account's copy is unchanged")
            }
            XCTAssertNil(r.coordinator.pendingGuestConflict)
            let left = UserDataVault.guestSnapshot(location: r.location)
            XCTAssertTrue(left.favorites.isEmpty, "either way the guest copy comes off")
            r.coordinator.offerGuestImport(left)
            XCTAssertNil(r.coordinator.pendingGuestImport, "nothing is offered at the next sign-in")
            r.accountStore.signOut()
        }
    }

    /// Round 17 M1, through a real import and server sync: the guest "102 Main St" seven metres
    /// from the account's "100 Main St" (full address unknown) is skipped for it, but the server
    /// never gets the neighbour's full address under "100 Main St". "Keep Account Version" leaves
    /// the account's copy as it was; only "Use This Phone's Version" gives it, with its name.
    func testANeighboursFullAddressWaitsForTheChoiceThroughASync() async throws {
        let full = "102 Main St, Springfield, IL 62701"
        for useGuest in [true, false] {
            let backend = StubBackend()
            let account100 = FavoritePlace(id: UUID(), title: "100 Main St", subtitle: "", latitude: 40.75360,
                                           longitude: -73.98380, isAddress: true, address: nil)
            let guest102 = FavoritePlace(id: UUID(), title: "102 Main St", subtitle: "", latitude: 40.75360 + 7.0 / 111_000,
                                         longitude: -73.98380, isAddress: true, address: full)
            backend.server.favorites = [account100]
            backend.revision = 1
            let r = rig(backend: backend, signedIn: nil)
            r.guest.set(encode([guest102]), forKey: guestKey(UserDataVault.favoritesKey))
            r.favorites.onChange = nil
            r.recents.onChange = nil
            r.accountStore.signIn(alice)
            await settle(r.coordinator)
            r.coordinator.offerGuestImport(UserDataVault.guestSnapshot(location: r.location))
            r.coordinator.importGuestData()
            await waitUntil { r.coordinator.pendingGuestConflict != nil }
            await settle(r.coordinator)
            XCTAssertEqual(r.coordinator.pendingGuestConflict,
                           .init(favorites: [guest102], accountNames: ["100 Main St"], spots: [guest102.id: account100.id]))
            XCTAssertEqual(backend.server.favorites, [account100], "the import gives the server no neighbour's address")
            XCTAssertEqual(r.favorites.favorites, [account100])

            if useGuest {
                let pushes = backend.pushes
                r.coordinator.useGuestVersion()
                await waitUntil { backend.pushes > pushes }
                await settle(r.coordinator)
                XCTAssertEqual(backend.server.favorites.map(\.id), [account100.id], "nothing added")
                XCTAssertEqual(backend.server.favorites.map(\.address), [full], "the person chose it")
                XCTAssertEqual(backend.server.favorites.map(\.displayTitle), ["102 Main St"])
            } else {
                r.coordinator.keepAccountVersion()
                await settle(r.coordinator)
                XCTAssertEqual(backend.server.favorites, [account100], "the account's copy is unchanged")
                XCTAssertEqual(r.favorites.favorites, [account100])
            }
            XCTAssertNil(r.coordinator.pendingGuestConflict)
            XCTAssertTrue(UserDataVault.guestSnapshot(location: r.location).favorites.isEmpty, "either way it comes off")
            r.accountStore.signOut()
        }
    }

    /// A guest address whose unknown full address agrees with two account addresses seven metres
    /// apart is ambiguous: through a real import and server sync, neither is renamed, no choice is
    /// offered, the guest copy is added as its own favorite and comes off the guest list, and the
    /// next sign-in offers nothing.
    func testAnAmbiguousGuestAddressRenamesNoNeighbourThroughASync() async throws {
        let backend = StubBackend()
        let a102 = FavoritePlace(id: UUID(), title: "102 Main St", subtitle: "", latitude: 40.75360 + 7.0 / 111_000,
                                 longitude: -73.98380, isAddress: true, address: "102 Main St, Springfield, IL 62701")
        let a100 = FavoritePlace(id: UUID(), title: "100 Main St", subtitle: "", latitude: 40.75360,
                                 longitude: -73.98380, isAddress: true, address: "100 Main St, Springfield, IL 62701")
        let guestCopy = FavoritePlace(id: UUID(), title: "100 Main Street", subtitle: "", latitude: 40.75362,
                                      longitude: -73.98380, isAddress: true, address: nil)
        backend.server.favorites = [a102, a100]
        backend.revision = 1
        let r = rig(backend: backend, signedIn: nil)
        r.guest.set(encode([guestCopy]), forKey: guestKey(UserDataVault.favoritesKey))
        r.favorites.onChange = nil
        r.recents.onChange = nil
        r.accountStore.signIn(alice)
        await settle(r.coordinator)
        r.coordinator.offerGuestImport(UserDataVault.guestSnapshot(location: r.location))
        r.coordinator.importGuestData()
        await waitUntil { backend.pushes > 0 }
        await settle(r.coordinator)

        XCTAssertEqual(backend.server.favorites.map(\.id), [a102.id, a100.id, guestCopy.id], "added as its own")
        XCTAssertEqual(backend.server.favorites.prefix(2).map(\.displayTitle), ["102 Main St", "100 Main St"], "neither renamed")
        XCTAssertNil(r.coordinator.pendingGuestConflict, "no choice that names neither")
        let left = UserDataVault.guestSnapshot(location: r.location)
        XCTAssertTrue(left.favorites.isEmpty, "the guest copy comes off")
        r.coordinator.offerGuestImport(left)
        XCTAssertNil(r.coordinator.pendingGuestImport, "nothing is offered at the next sign-in")
        r.accountStore.signOut()
    }

    func testAGuestImportNeverCompletesIntoTheNextAccount() async throws {
        let backend = StubBackend()
        let r = rig(backend: backend, signedIn: nil)
        let cafe = favorite("Cafe")
        r.guest.set(encode([cafe]), forKey: guestKey(UserDataVault.favoritesKey))
        r.accountStore.signIn(alice)
        r.coordinator.offerGuestImport(UserDataVault.guestSnapshot(location: r.location))
        backend.failPush = true
        r.coordinator.importGuestData()
        await waitUntil { backend.pushStarted }
        // Alice signs out before it synced; Bob signs in and syncs.
        _ = await r.coordinator.signOut(discardingUnsynced: true)
        backend.failPush = false
        r.accountStore.signIn(bob)
        await settle(r.coordinator)
        XCTAssertEqual(UserDataVault.guestSnapshot(location: r.location).favorites, [cafe], "Alice's import never synced: the guest copy stays")
        XCTAssertFalse(r.favorites.favorites.contains { $0.id == cafe.id }, "and Bob never gets it")
        r.accountStore.signOut()
    }

    // MARK: - Spotlight

    /// A's update is still with Core Spotlight when the phone signs out: the guest's list is the
    /// last thing indexed, and A's items are never indexed after the guest's clear.
    nonisolated func testSpotlightUpdatesRunOneAtATimeNewestLast() {
        let index = HeldIndex()
        let serial = SpotlightIndexer.Serial(index: index)
        let alices = SpotlightIndexer.items(for: [favorite("Alice's home"), favorite("Alice's office")])
        let guests = SpotlightIndexer.items(for: [favorite("Guest cafe")])

        serial.replace(with: alices)
        XCTAssertEqual(index.log, ["delete"])
        // Signed out while Alice's clear is still running.
        serial.replace(with: guests)
        serial.replace(with: guests)
        XCTAssertEqual(index.log, ["delete"], "nothing starts until the running update finishes")
        index.complete()      // Alice's clear: superseded, so Alice's items are not indexed.
        XCTAssertEqual(index.log, ["delete", "delete"])
        index.complete()      // the guest's clear
        XCTAssertEqual(index.log, ["delete", "delete", "index Guest cafe"])
        index.complete()
        XCTAssertTrue(serial.isIdle)

        // Alice's index call itself is out when the sign-out comes: the guest's clear waits for it.
        index.log = []
        serial.replace(with: alices)
        index.complete()
        XCTAssertEqual(index.log, ["delete", "index Alice's home,Alice's office"])
        serial.replace(with: guests)
        XCTAssertEqual(index.log.count, 2, "no clear while Alice's index is running")
        index.complete()
        index.complete()
        index.complete()
        XCTAssertEqual(index.log, ["delete", "index Alice's home,Alice's office", "delete", "index Guest cafe"])
        XCTAssertTrue(serial.isIdle)
    }

    // MARK: - Tower messages

    /// A fetch of Tower's messages started for Alice comes back after she signed out: dropped.
    func testTowerMessagesFromThePreviousAccountAreDropped() async throws {
        let gate = MessageGate()
        let service = RemoteConfigService(defaults: flags, fetchMessages: { try await gate.next() })
        let fetching = Task { await service.refreshMessages() }
        await waitUntil { gate.waiting == 1 }
        // Alice signs out while her messages are on the way.
        AccountSession.advance()
        service.accountChanged()
        gate.answer(Self.messages(["For Alice only"]))
        // The refetch for the new session goes out; Alice's reply was dropped.
        await waitUntil { gate.waiting == 1 }
        XCTAssertTrue(service.pendingMessages.isEmpty)
        gate.answer(Self.messages(["For everyone"]))
        await fetching.value
        XCTAssertEqual(service.pendingMessages.map(\.title), ["For everyone"])
    }

    private static func messages(_ titles: [String]) -> Data {
        let rows = titles.map { #"{"id":"\#(UUID().uuidString.lowercased())","title":"\#($0)","body":"b","level":"info","url":null,"created_at":"2026-12-06T00:00:00Z"}"# }
        return Data("[\(rows.joined(separator: ","))]".utf8)
    }

    // MARK: - Widget

    /// A trip published in one session never shows in another, even for the same person signing
    /// in again, and a relaunch for the same person keeps it.
    func testWidgetEntriesAreBoundToTheAccountSession() throws {
        let suite = "WidgetSession-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let trip = NavigationWidgetDataStore.TripSnapshot(arrivalDate: .now.addingTimeInterval(600), remainingMinutes: 10)
        let aliceOwner = UserDataScope.account(alice.id).widgetOwner

        NavigationWidgetDataStore.setOwner(aliceOwner, newSession: true, defaults: defaults)
        NavigationWidgetDataStore.publish(trip, defaults: defaults)
        NavigationWidgetDataStore.setHomeSaved(true, defaults: defaults)
        XCTAssertNotNil(NavigationWidgetDataStore.currentSnapshot(defaults: defaults))

        // A relaunch, still Alice: kept.
        NavigationWidgetDataStore.setOwner(aliceOwner, newSession: false, defaults: defaults)
        XCTAssertNotNil(NavigationWidgetDataStore.currentSnapshot(defaults: defaults))
        XCTAssertTrue(NavigationWidgetDataStore.isHomeSaved(defaults: defaults))

        // Signed out and back in as Alice (a new session): the old trip and Home are gone.
        NavigationWidgetDataStore.setOwner(UserDataScope.guest.widgetOwner, newSession: true, defaults: defaults)
        XCTAssertNil(NavigationWidgetDataStore.currentSnapshot(defaults: defaults))
        NavigationWidgetDataStore.setOwner(aliceOwner, newSession: true, defaults: defaults)
        XCTAssertNil(NavigationWidgetDataStore.currentSnapshot(defaults: defaults), "an earlier session's trip")
        XCTAssertFalse(NavigationWidgetDataStore.isHomeSaved(defaults: defaults))

        // An owner written by an older build (no session) shows nothing.
        defaults.set(aliceOwner, forKey: "com.danielguzman.waypoint.widget.owner")
        XCTAssertNil(NavigationWidgetDataStore.owner(in: defaults))
    }

    /// The widget is redrawn only when it would look different: the minutes, the arrival minute,
    /// or whose trip it is.
    func testTheWidgetLooksTheSameUntilAMinuteChanges() {
        typealias Trip = NavigationWidgetDataStore.TripSnapshot
        let noon = Date(timeIntervalSinceReferenceDate: 60_000)
        let shown = Trip(arrivalDate: noon.addingTimeInterval(5), remainingMinutes: 10, owner: "a")
        func same(_ other: Trip) -> Bool { NavigationWidgetDataStore.looksTheSame(shown, other) }
        XCTAssertTrue(same(Trip(arrivalDate: noon.addingTimeInterval(50), remainingMinutes: 10, owner: "a")))
        XCTAssertFalse(same(Trip(arrivalDate: noon.addingTimeInterval(61), remainingMinutes: 10, owner: "a")))
        XCTAssertFalse(same(Trip(arrivalDate: noon.addingTimeInterval(5), remainingMinutes: 9, owner: "a")))
        XCTAssertFalse(same(Trip(arrivalDate: noon.addingTimeInterval(5), remainingMinutes: 10, owner: "b")))
    }

    // MARK: - CarPlay

    /// A Favorites or Recents list left open on the car across an account change: its rows stop
    /// answering, for another account, for the guest, and for the same account signing in again.
    func testACarListLeftOpenStopsAnsweringWhenTheAccountChanges() {
        let alices = UserDataScope.account(alice.id)
        let owner = CarListOwner(scope: alices)
        XCTAssertTrue(owner.isCurrent(scope: alices), "Alice's own list, still open for her")
        XCTAssertFalse(owner.isCurrent(scope: .guest), "signed out underneath it")
        XCTAssertFalse(owner.isCurrent(scope: .account(bob.id)), "Bob signed in underneath it")
        AccountSession.advance()   // out
        AccountSession.advance()   // and Alice back in: a new session
        XCTAssertFalse(owner.isCurrent(scope: alices), "a list from her previous session")
        XCTAssertTrue(CarListOwner(scope: alices).isCurrent(scope: alices), "a list built now answers")
    }

    /// A Dashboard tap still waiting, or a place browsed on the phone, from before a sign-in or
    /// sign-out never reaches the car's screen.
    func testCarQueuesDropTheOutgoingAccountsPlaces() {
        CarDashboardShortcut.post(.place(.init(latitude: 40.7, longitude: -74), name: "Home"))
        AccountSession.advance()
        XCTAssertNil(CarDashboardShortcut.take(), "tapped for the previous account")

        CarDashboardShortcut.post(.favorites)
        XCTAssertNotNil(CarDashboardShortcut.take(), "same session: taken")
        CarDashboardShortcut.post(.favorites)
        CarDashboardShortcut.cancel()
        XCTAssertNil(CarDashboardShortcut.take())

        let handoff = CarHandoff.shared
        handoff.reset()
        defer { handoff.reset() }
        XCTAssertTrue(handoff.post(name: "Alice's dentist", coordinate: .init(latitude: 40.75, longitude: -73.99)))
        XCTAssertNotNil(handoff.current)
        AccountSession.advance()
        XCTAssertNil(handoff.current, "browsed before the account changed")
    }
}

// MARK: - Google: one account's 429 isn't another's

@MainActor
final class GoogleCallerIsolationTests: XCTestCase {
    override func tearDown() {
        StubbedURLProtocol.handler = nil
        GoogleCallGate.resetPauses()
        super.tearDown()
    }

    func testAliceRunningOutLeavesBobAlone() async throws {
        let alice = GoogleProxy.Caller(token: "alice.jwt", userID: "aaaaaaaa-1111-4222-8333-444455556666")
        let bob = GoogleProxy.Caller(token: "bob.jwt", userID: "bbbbbbbb-1111-4222-8333-444455556666")
        let current = Box(alice)
        var proxy = GoogleProxy.test
        proxy.session = { current.value }
        StubbedURLProtocol.handler = { request in
            request.value(forHTTPHeaderField: "Authorization") == "Bearer alice.jwt"
                ? (429, Data(#"{"limit":"user"}"#.utf8))
                : (200, Data(#"{"places":[]}"#.utf8))
        }
        let route = GoogleProxy.Route.placeDetails(id: "ChIJabcdefghij", fieldMask: "id")
        do {
            _ = try await proxy.send(route, kind: .details, gated: false, session: Self.session())
            XCTFail("expected .disabled")
        } catch GooglePlacesError.disabled {}
        XCTAssertTrue(GoogleCallGate.isPaused(.details, user: alice.userID))

        // Bob signs in on the same phone.
        current.value = bob
        XCTAssertFalse(GoogleCallGate.isPaused(.details, user: bob.userID))
        let data = try await proxy.send(route, kind: .details, gated: false, session: Self.session())
        XCTAssertEqual(String(data: data, encoding: .utf8), #"{"places":[]}"#)
        XCTAssertFalse(GoogleCallGate.isPaused(.places), "nor everyone")
        XCTAssertFalse(GoogleCallGate.isPaused(.details, user: nil))
    }

    nonisolated static func session(_ protocolClass: AnyClass = StubbedURLProtocol.self) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [protocolClass] + (configuration.protocolClasses ?? []).filter { $0 == BlockGoogleURLProtocol.self }
        return URLSession(configuration: configuration)
    }
}

// MARK: - Photo proxy: exact origin

final class PhotoProxyOriginTests: XCTestCase {
    override func tearDown() {
        RedirectingURLProtocol.reset()
        GoogleCallGate.resetPauses()
        super.tearDown()
    }

    func testOnlyTheExactPhotoEndpointGetsCredentials() throws {
        let proxy = GoogleProxy.test
        let good = try XCTUnwrap(proxy.photoURL(photoName: "places/ChIJabcdefghij/photos/AUc7tx", maxWidth: 800))
        XCTAssertTrue(proxy.owns(good))
        for bad in [
            "https://test-ref.supabase.co:8443/functions/v1/google/places/photo?name=places/ChIJabcdefghij/photos/AUc7tx&maxWidth=800",
            "https://test-ref.supabase.co/functions/v1/googlex/places/photo?name=places/ChIJabcdefghij/photos/AUc7tx&maxWidth=800",
            "https://test-ref.supabase.co/functions/v1/google/places/photo/extra?name=places/ChIJabcdefghij/photos/AUc7tx&maxWidth=800",
            "https://test-ref.supabase.co/functions/v1/google/places/details?name=places/ChIJabcdefghij/photos/AUc7tx&maxWidth=800",
            "https://test-ref.supabase.co/functions/v1/google/places/photo?name=places/ChIJabcdefghij/photos/AUc7tx&maxWidth=800&x=1",
            "https://test-ref.supabase.co/functions/v1/google/places/photo?name=../../rest/v1/x&maxWidth=800",
            "https://user:pw@test-ref.supabase.co/functions/v1/google/places/photo?name=places/ChIJabcdefghij/photos/AUc7tx&maxWidth=800",
            "https://test-ref.supabase.co.evil.example/functions/v1/google/places/photo?name=places/ChIJabcdefghij/photos/AUc7tx&maxWidth=800",
            "http://test-ref.supabase.co/functions/v1/google/places/photo?name=places/ChIJabcdefghij/photos/AUc7tx&maxWidth=800",
            "https://test-ref.supabase.co/functions/v1/google/places/photo?name=x",
        ] {
            XCTAssertFalse(proxy.owns(URL(string: bad)!), bad)
        }
        XCTAssertTrue(GoogleProxy.sameOrigin(URL(string: "https://test-ref.supabase.co:443/a")!, URL(string: "https://TEST-REF.supabase.co/b")!))
    }

    func testARedirectToAnotherPortLosesTheCredentials() {
        var request = URLRequest(url: URL(string: "https://test-ref.supabase.co:8443/functions/v1/google/x")!)
        GoogleProxy.test.authorize(&request, bearer: "user.jwt")
        let original = URL(string: "https://test-ref.supabase.co/functions/v1/google/places/photo")!
        let redirected = RedirectCredentialStripper.redirect(request, from: original)
        XCTAssertNotNil(redirected)
        XCTAssertNil(redirected?.value(forHTTPHeaderField: "Authorization"), "same host, other port: another server")
        XCTAssertNil(redirected?.value(forHTTPHeaderField: "apikey"))
    }

    /// The proxy answers with a redirect to Google's image host; a refusal from there is not
    /// Kova's budget and pauses nothing.
    func testARefusalFromTheImageHostPausesNothing() async throws {
        let url = try XCTUnwrap(GoogleProxy.test.photoURL(photoName: "places/ChIJabcdefghij/photos/AUc7tx", maxWidth: 800))
        RedirectingURLProtocol.imageStatus = 429
        do {
            _ = try await GoogleProxy.test.fetch(url, session: GoogleCallerIsolationTests.session(RedirectingURLProtocol.self))
            XCTFail("expected a failure")
        } catch GooglePlacesError.requestFailed(let status) {
            XCTAssertEqual(status, 429)
        }
        XCTAssertFalse(GoogleCallGate.isPaused(.places))
        XCTAssertFalse(GoogleCallGate.isPaused(.photo, user: nil))
        XCTAssertEqual(RedirectingURLProtocol.imageRequestAuthorization, [nil], "the image host never saw Kova's credentials")

        // The proxy itself refusing still pauses.
        RedirectingURLProtocol.reset()
        RedirectingURLProtocol.proxyStatus = 429
        do {
            _ = try await GoogleProxy.test.fetch(url, session: GoogleCallerIsolationTests.session(RedirectingURLProtocol.self))
            XCTFail("expected .disabled")
        } catch GooglePlacesError.disabled {}
        XCTAssertTrue(GoogleCallGate.isPaused(.places))
    }
}

// MARK: - MTA Bus Time through the proxy

final class BusTimeProxyTests: XCTestCase {
    /// Through the proxy no MTA key is sent (a direct build calls Bus Time itself:
    /// `DirectTransportTests`).
    func testTheProxyRequestCarriesNoMTAKey() throws {
        let request = try GoogleProxy.test.busArrivalsRequest(line: "B43", stopID: "MTA_305287", bearer: nil)
        XCTAssertEqual(request.url?.absoluteString, "https://test-ref.supabase.co/functions/v1/google/mta/bus-arrivals")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apikey"), "anon-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-kova-platform"), "ios")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: AnyHashable])
        XCTAssertEqual(body, ["line": "B43", "stopId": "MTA_305287", "maxVisits": 4], "the contract's fields only: no key")
        XCTAssertNil(request.url?.query)
    }

    func testTheProxyIsAskedForAsManyBusesAsTheDirectCall() throws {
        for (asked, sent) in [(10, 10), (50, 10), (0, 1)] {
            let request = try GoogleProxy.test.busArrivalsRequest(line: "M15", stopID: "MTA_401921", maxVisits: asked, bearer: nil)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            XCTAssertEqual(body["maxVisits"] as? Int, sent, "the server takes 1 to 10")
        }
    }

    @MainActor
    func testWithoutTheProxyBusesKeepScheduledTimes() async {
        let service = MTABusRealtimeService(proxy: nil)
        XCTAssertFalse(service.isConfigured)
        await service.load(line: "B43", boardingStopID: "MTA_000000")
        XCTAssertTrue(service.arrivals.isEmpty)
    }
}

// MARK: - The PostgREST write

/// The real `SupabaseBackend.push`, against a stubbed PostgREST: the write is conditional on the
/// version pulled, moves it on, and an empty reply is a conflict.
final class SyncWritePathTests: XCTestCase {
    override func tearDown() {
        StubbedURLProtocol.handler = nil
        super.tearDown()
    }

    static let u1 = "6f1c0a2e-1111-4222-8333-444455556666"

    func testThePushIsConditionalAndMovesTheRevisionOn() async throws {
        let seen = RequestLog()
        let time = "2026-12-06T04:40:14.123456Z"
        let revision = time + "#7"
        // 1: the row comes back with this write's time. 2: nothing replaced (another device, or
        // the database's newest-wins trigger). 3: a row with someone else's time.
        StubbedURLProtocol.handler = { request in
            guard request.url?.path.hasPrefix("/rest/") == true else { return (200, Data("{}".utf8)) }
            seen.append(request)
            let sent = (try? JSONSerialization.jsonObject(with: request.bodyData ?? Data()) as? [String: Any])?["updated_at"] as? String ?? ""
            switch seen.count {
            case 1: return (200, Data(#"[{"updated_at":"\#(sent)","version":8}]"#.utf8))
            case 2: return (200, Data("[]".utf8))
            default: return (200, Data(#"[{"updated_at":"2030-01-01T00:00:00+00:00","version":8}]"#.utf8))
            }
        }
        let backend = SupabaseBackend(connection: Self.connection(sessionFor: Self.u1), appAccountID: { Self.u1 })
        let account = Account(id: Self.u1, provider: .apple)
        let snapshot = SyncSnapshot(favorites: [], recents: [], updatedAt: Date(timeIntervalSince1970: 0), revision: revision)

        try await backend.push(snapshot, for: account)
        let request = try XCTUnwrap(seen.first)
        XCTAssertEqual(request.httpMethod, "PATCH")
        let query = try XCTUnwrap(request.url?.query(percentEncoded: false))
        XCTAssertTrue(query.contains("user_id=eq.\(Self.u1)"), query)
        XCTAssertTrue(query.contains("updated_at=eq.\(time)"), query)
        XCTAssertTrue(query.contains("version=eq.7"), query)
        XCTAssertTrue(query.contains("select=updated_at,version"), "the write is read back: \(query)")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.bodyData)) as? [String: Any])
        let written = try XCTUnwrap(body["updated_at"] as? String)
        // The SDK writes UTC without a zone ("…T04:40:14.125"), which Postgres reads as UTC.
        let zoned = written.hasSuffix("Z") || written.dropFirst(19).contains(where: { $0 == "+" || $0 == "-" }) ? written : written + "Z"
        let writtenDate = try XCTUnwrap(Formatters.iso8601FractionalSeconds.date(from: zoned) ?? Formatters.iso8601.date(from: zoned), "updated_at \(written)")
        XCTAssertGreaterThan(writtenDate, try XCTUnwrap(SupabaseBackend.revisionDate(time)),
                             "a slow clock still writes after the revision it replaces")
        let exact = try XCTUnwrap(SupabaseBackend.revisionDate("2026-12-06T04:40:14.123Z")).addingTimeInterval(0.000456)
        XCTAssertGreaterThan(writtenDate, exact, "after the revision's microseconds too")

        do {
            try await backend.push(snapshot, for: account)
            XCTFail("nothing replaced: a conflict")
        } catch SyncError.conflict {}
        do {
            try await backend.push(snapshot, for: account)
            XCTFail("the row holds another write's time: a conflict, not an acknowledgement")
        } catch SyncError.conflict {}
    }

    /// Where the database keeps the `version` counter, the write is conditional on the one
    /// pulled and must come back exactly one on. A database without it can't promise one writer
    /// per version, so nothing syncs until it's updated.
    func testThePushIsConditionalOnTheRevisionCounter() async throws {
        let seen = RequestLog()
        let bump = Box(Int64(1))
        StubbedURLProtocol.handler = { request in
            guard request.url?.path.hasPrefix("/rest/") == true else { return (200, Data("{}".utf8)) }
            seen.append(request)
            if request.httpMethod == "GET" {
                return (200, Data(#"[{"favorites":[],"recents":[],"updated_at":"2026-12-06T04:40:14.123456+00:00","version":7}]"#.utf8))
            }
            let sent = (try? JSONSerialization.jsonObject(with: request.bodyData ?? Data()) as? [String: Any])?["updated_at"] as? String ?? ""
            return (200, Data(#"[{"updated_at":"\#(sent)","version":\#(7 + bump.value)}]"#.utf8))
        }
        let backend = SupabaseBackend(connection: Self.connection(sessionFor: Self.u1), appAccountID: { Self.u1 })
        let account = Account(id: Self.u1, provider: .apple)
        var pulled = try await backend.pull(for: account)
        XCTAssertEqual(pulled.revision, "2026-12-06T04:40:14.123456Z#7")
        pulled.updatedAt = Date()
        try await backend.push(pulled, for: account)
        let write = try XCTUnwrap(seen.all.last)
        let query = try XCTUnwrap(write.url?.query(percentEncoded: false))
        XCTAssertTrue(query.contains("version=eq.7"), query)
        XCTAssertTrue(query.contains("updated_at=eq.2026-12-06T04:40:14.123456Z"), query)

        bump.value = 2
        do {
            try await backend.push(pulled, for: account)
            XCTFail("two writes landed on the row pulled: not this one alone")
        } catch SyncError.conflict {}

        // A database without the counter: asked again without it, and the write goes on time alone.
        let old = RequestLog()
        StubbedURLProtocol.handler = { request in
            guard request.url?.path.hasPrefix("/rest/") == true else { return (200, Data("{}".utf8)) }
            old.append(request)
            if request.url?.query?.contains("version") == true {
                return (400, Data(#"{"code":"42703","message":"column sync_snapshots.version does not exist"}"#.utf8))
            }
            return (200, Data(#"[{"favorites":[],"recents":[],"updated_at":"2026-12-06T04:40:14.123456+00:00"}]"#.utf8))
        }
        do {
            _ = try await backend.pull(for: account)
            XCTFail("no counter: no sync")
        } catch SyncError.serverOutdated {}
        do {
            try await backend.push(SyncSnapshot(favorites: [], recents: [], updatedAt: Date(), revision: "2026-12-06T04:40:14.123456Z"),
                                   for: account)
            XCTFail("a time-only revision is never written against")
        } catch SyncError.serverOutdated {}
        XCTAssertEqual(old.count, 1, "and nothing was written")
    }

    /// The newest-wins trigger refuses an older write (40001): a conflict, so the coordinator
    /// pulls the newer copy, merges and writes again.
    func testAStaleWriteRefusalIsAConflict() async throws {
        StubbedURLProtocol.handler = { request in
            guard request.url?.path.hasPrefix("/rest/") == true else { return (200, Data("{}".utf8)) }
            return (400, Data(#"{"code":"40001","message":"stale snapshot: the stored copy is newer"}"#.utf8))
        }
        let backend = SupabaseBackend(connection: Self.connection(sessionFor: Self.u1), appAccountID: { Self.u1 })
        for revision in ["2026-12-06T04:40:14.123456Z#7", nil] {
            do {
                try await backend.push(SyncSnapshot(favorites: [], recents: [], updatedAt: Date(), revision: revision),
                                       for: Account(id: Self.u1, provider: .apple))
                XCTFail("a refused write never counts")
            } catch SyncError.conflict {}
        }
    }

    /// A clock more than five minutes fast (23514): once more at the database's time from the
    /// refusal (never at or before the pulled row's). A second clock refusal is surfaced.
    func testAFastClockRetriesOnceThenAsksForTheClock() async throws {
        let time = "2026-12-06T04:40:14.123456Z"
        let revision = time + "#7"
        let refuseAll = Box(false)
        let times = Box<[String]>([])
        StubbedURLProtocol.handler = { request in
            guard request.url?.path.hasPrefix("/rest/") == true else { return (200, Data("{}".utf8)) }
            let sent = (try? JSONSerialization.jsonObject(with: request.bodyData ?? Data()) as? [String: Any])?["updated_at"] as? String ?? ""
            times.value.append(sent)
            if times.value.count == 1 || refuseAll.value {
                return (400, Data(#"{"code":"23514","details":"server_time=2026-12-06T04:40:14.000Z","message":"sync_snapshots.updated_at is in the future (check the device clock)"}"#.utf8))
            }
            return (200, Data(#"[{"updated_at":"\#(sent)","version":8}]"#.utf8))
        }
        let backend = SupabaseBackend(connection: Self.connection(sessionFor: Self.u1), appAccountID: { Self.u1 })
        let account = Account(id: Self.u1, provider: .apple)
        let fast = SyncSnapshot(favorites: [], recents: [], updatedAt: Date().addingTimeInterval(3600), revision: revision)

        try await backend.push(fast, for: account)
        XCTAssertEqual(times.value.count, 2, "one retry")
        let retried = try XCTUnwrap(times.value.last)
        let zoned = retried.hasSuffix("Z") ? retried : retried + "Z"
        let retriedDate = try XCTUnwrap(Formatters.iso8601FractionalSeconds.date(from: zoned))
        let pulled = try XCTUnwrap(SupabaseBackend.revisionDate(time))
        XCTAssertEqual(retriedDate.timeIntervalSince(pulled), 0.001, accuracy: 0.0005, "just after the row it replaces")

        refuseAll.value = true
        times.value = []
        do {
            try await backend.push(fast, for: account)
            XCTFail("refused twice")
        } catch SyncError.clockAhead {}
        XCTAssertEqual(times.value.count, 2, "never more than one retry")

        // The refusal carries the database's time (kova-web 20261205140000): the retry uses it.
        let serverTime = "2026-12-06T05:00:00.000Z"
        StubbedURLProtocol.handler = { request in
            guard request.url?.path.hasPrefix("/rest/") == true else { return (200, Data("{}".utf8)) }
            let sent = (try? JSONSerialization.jsonObject(with: request.bodyData ?? Data()) as? [String: Any])?["updated_at"] as? String ?? ""
            times.value.append(sent)
            if times.value.count == 1 {
                return (400, Data(#"{"code":"23514","details":"server_time=\#(serverTime)","message":"sync_snapshots.updated_at is in the future (check the device clock)"}"#.utf8))
            }
            return (200, Data(#"[{"updated_at":"\#(sent)","version":\#(request.httpMethod == "POST" ? 1 : 8)}]"#.utf8))
        }
        for snapshot in [fast, SyncSnapshot(favorites: [], recents: [], updatedAt: Date().addingTimeInterval(3600))] {
            times.value = []
            try await backend.push(snapshot, for: account)
            XCTAssertEqual(times.value.count, 2)
            let stamped = try XCTUnwrap(times.value.last)
            let date = try XCTUnwrap(Formatters.iso8601FractionalSeconds.date(from: stamped.hasSuffix("Z") ? stamped : stamped + "Z"))
            XCTAssertEqual(date.timeIntervalSince(try XCTUnwrap(Formatters.iso8601FractionalSeconds.date(from: serverTime))), 0, accuracy: 0.0005,
                           "stamped by the database's clock")
        }
        XCTAssertEqual(SupabaseBackend.serverTime("server_time=2026-12-06T05:00:00.000Z"),
                       Formatters.iso8601FractionalSeconds.date(from: serverTime))
        XCTAssertNil(SupabaseBackend.serverTime("nothing here"))
    }

    func testSnapshotSizeViolationDoesNotRetryWithTheClock() async throws {
        let requests = Box(0)
        StubbedURLProtocol.handler = { request in
            guard request.url?.path.hasPrefix("/rest/") == true else { return (200, Data("{}".utf8)) }
            requests.value += 1
            return (400, Data(#"{"code":"23514","message":"violates check constraint sync_snapshots_size_cap","details":"Failing row"}"#.utf8))
        }
        let backend = SupabaseBackend(connection: Self.connection(sessionFor: Self.u1), appAccountID: { Self.u1 })
        let snapshot = SyncSnapshot(favorites: [], recents: [], updatedAt: Date(), revision: "2026-12-06T04:40:14.123456Z#7")
        do {
            try await backend.push(snapshot, for: Account(id: Self.u1, provider: .apple))
            XCTFail("a size refusal must surface")
        } catch let error as PostgrestError {
            XCTAssertEqual(error.code, "23514")
            XCTAssertTrue(error.message.contains("sync_snapshots_size_cap"))
        }
        XCTAssertEqual(requests.value, 1)
    }

    /// Tower 0027's `sync_snapshots_touch` stamps `least(sent, now())`: with this phone's clock a
    /// little ahead the row comes back with an earlier time. Committed all the same: one
    /// version on and holding exactly what was sent, it's acknowledged, with the server's time
    /// and revision. Other content, or another version, is still a conflict.
    func testAClampedWriteIsAcknowledgedByItsContent() async throws {
        let clamped = "2026-12-06T04:39:00.250+00:00"
        let reply = Box(#"[{"updated_at":"\#(clamped)","version":8,"favorites":[],"recents":[]}]"#)
        let reread = Box(#"[]"#)
        let methods = Box<[String]>([])
        StubbedURLProtocol.handler = { request in
            guard request.url?.path.hasPrefix("/rest/") == true else { return (200, Data("{}".utf8)) }
            methods.value.append(request.httpMethod ?? "")
            return (200, Data((request.httpMethod == "GET" ? reread.value : reply.value).utf8))
        }
        let backend = SupabaseBackend(connection: Self.connection(sessionFor: Self.u1), appAccountID: { Self.u1 })
        let account = Account(id: Self.u1, provider: .apple)
        let snapshot = SyncSnapshot(favorites: [], recents: [], updatedAt: Date(), revision: "2026-12-06T04:38:00.000000Z#7")

        let receipt = try await backend.push(snapshot, for: account)
        XCTAssertEqual(receipt.revision, "2026-12-06T04:39:00.250Z#8", "the server's own stamp")
        XCTAssertEqual(receipt.updatedAt, Formatters.iso8601FractionalSeconds.date(from: "2026-12-06T04:39:00.250Z"))
        XCTAssertEqual(methods.value, ["PATCH"], "the reply carried the content: no read-back")

        // Another write's content at that version: not this one.
        let other = String(decoding: try JSONEncoder().encode([favorite("Someone else's")]), as: UTF8.self)
        reply.value = #"[{"updated_at":"\#(clamped)","version":8,"favorites":\#(other),"recents":[]}]"#
        do {
            try await backend.push(snapshot, for: account)
            XCTFail("other content is a conflict")
        } catch SyncError.conflict {}

        // Two versions on: someone else's write landed too.
        reply.value = #"[{"updated_at":"\#(clamped)","version":9,"favorites":[],"recents":[]}]"#
        do {
            try await backend.push(snapshot, for: account)
            XCTFail("two writes on the pulled row")
        } catch SyncError.conflict {}

        // A reply without the content: read back and compared.
        reply.value = #"[{"updated_at":"\#(clamped)","version":8}]"#
        reread.value = #"[{"updated_at":"\#(clamped)","version":8,"favorites":[],"recents":[]}]"#
        methods.value = []
        let readBack = try await backend.push(snapshot, for: account)
        XCTAssertEqual(methods.value, ["PATCH", "GET"])
        XCTAssertEqual(readBack.revision, "2026-12-06T04:39:00.250Z#8")
        reread.value = #"[{"updated_at":"\#(clamped)","version":9,"favorites":[],"recents":[]}]"#
        do {
            try await backend.push(snapshot, for: account)
            XCTFail("moved on again by the time it was read back")
        } catch SyncError.conflict {}
    }

    func testTheServersEchoOfTheWriteTimeIsRecognised() throws {
        let sent = try XCTUnwrap(Formatters.iso8601FractionalSeconds.date(from: "2026-12-06T04:40:14.125Z"))
        XCTAssertTrue(SupabaseBackend.isSameWrite("2026-12-06T04:40:14.125+00:00", sent))
        XCTAssertTrue(SupabaseBackend.isSameWrite("2026-12-06T04:40:14.125", sent), "zone-less is UTC")
        XCTAssertTrue(SupabaseBackend.isSameWrite("2026-12-06T04:40:14.125Z", sent))
        XCTAssertFalse(SupabaseBackend.isSameWrite("2026-12-06T04:40:14.130+00:00", sent))
        XCTAssertFalse(SupabaseBackend.isSameWrite("garbage", sent))
    }

    func testDeletionRefusesASessionThatIsntTheAccount() async throws {
        let seen = RequestLog()
        StubbedURLProtocol.handler = { request in
            seen.append(request)
            return (500, Data())
        }
        let backend = SupabaseBackend(connection: Self.connection(), appAccountID: { Self.u1 })
        do {
            try await backend.deleteAccount(userID: Self.u1, appleAuthorizationCode: nil)
            XCTFail("no session: nothing may be deleted")
        } catch {}
        let other = SupabaseBackend(connection: Self.connection(sessionFor: "bbbbbbbb-1111-4222-8333-444455556666"), appAccountID: { Self.u1 })
        do {
            try await other.deleteAccount(userID: Self.u1, appleAuthorizationCode: "code")
            XCTFail("someone else's session: nothing may be deleted")
        } catch {}
        XCTAssertEqual(seen.count, 0, "neither delete-account nor delete_my_account was called")
    }

    func testDeletionSendsTheAppleCodeThenDropsTheSession() async throws {
        let seen = RequestLog()
        StubbedURLProtocol.handler = { request in
            seen.append(request)
            return (200, Data(#"{"deleted":true}"#.utf8))
        }
        let connection = Self.connection(sessionFor: Self.u1)
        let backend = SupabaseBackend(connection: connection, appAccountID: { Self.u1 })
        try await backend.deleteAccount(userID: Self.u1, appleAuthorizationCode: "apple-code")
        let request = try XCTUnwrap(seen.first)
        XCTAssertEqual(request.url?.path, "/functions/v1/delete-account")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.bodyData)) as? [String: Any])
        XCTAssertEqual(body["appleAuthorizationCode"] as? String, "apple-code")
        XCTAssertEqual(body["appleClientId"] as? String, Bundle.main.bundleIdentifier)
        XCTAssertNil(connection.client.auth.currentSession, "the deleted account's session is gone from this device")
    }

    func testTheServersAppleConfirmationRefusalReadsAsInstructions() async throws {
        StubbedURLProtocol.handler = { _ in (400, Data(#"{"error":"Confirm with Apple to delete this account"}"#.utf8)) }
        defer { StubbedURLProtocol.handler = nil }
        let connection = Self.connection(sessionFor: Self.u1)
        let backend = SupabaseBackend(connection: connection, appAccountID: { Self.u1 })
        do {
            try await backend.deleteAccount(userID: Self.u1, appleAuthorizationCode: nil)
            XCTFail("a refusal must surface")
        } catch SyncError.appleConfirmationNeeded {
            XCTAssertTrue(SyncError.appleConfirmationNeeded.localizedDescription.contains("Continue when Apple asks"))
        }
        XCTAssertNotNil(connection.client.auth.currentSession, "not deleted: the session stays")
    }

    func testTheLinkedAppleIdentityIsReadFromAuthWithTheAccountsToken() async throws {
        let seen = RequestLog()
        StubbedURLProtocol.handler = { request in
            seen.append(request)
            return (200, Data(#"{"id":"x","identities":[{"provider":"google"},{"provider":"apple"}]}"#.utf8))
        }
        defer { StubbedURLProtocol.handler = nil }
        let backend = SupabaseBackend(connection: Self.connection(sessionFor: Self.u1), appAccountID: { Self.u1 })
        let linked = try await backend.hasLinkedAppleIdentity(userID: Self.u1)
        XCTAssertTrue(linked)
        let request = try XCTUnwrap(seen.first)
        XCTAssertEqual(request.url?.path, "/auth/v1/user")
        XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer ") ?? false)
        XCTAssertNotEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer anon-key")
        XCTAssertFalse(try SupabaseBackend.linksApple(userJSON: Data(#"{"identities":[{"provider":"google"}],"app_metadata":{"providers":["google"]}}"#.utf8)))
        XCTAssertTrue(try SupabaseBackend.linksApple(userJSON: Data(#"{"identities":[],"app_metadata":{"providers":["google","apple"]}}"#.utf8)))

        let other = SupabaseBackend(connection: Self.connection(sessionFor: "bbbbbbbb-1111-4222-8333-444455556666"), appAccountID: { Self.u1 })
        do {
            _ = try await other.hasLinkedAppleIdentity(userID: Self.u1)
            XCTFail("someone else's session must not answer for the account")
        } catch {}
    }

    /// A connection whose keychain (here, memory) holds a session for `userID`, valid for
    /// `expiresIn` seconds (negative: already expired, so using it means a refresh).
    static func connection(sessionFor userID: String? = nil, expiresIn: TimeInterval = 3600) -> SupabaseBackend.Connection {
        let storage = MemoryAuthStorage()
        if let userID { storeSession(for: userID, in: storage, expiresIn: expiresIn) }
        let transport = stubTransport()
        let url = URL(string: "https://test-ref.supabase.co")!
        let client = SupabaseClient(
            supabaseURL: url,
            supabaseKey: "anon-key",
            options: SupabaseClientOptions(auth: .init(storage: storage, autoRefreshToken: false, emitLocalSessionAsInitialSession: true),
                                           global: .init(session: transport))
        )
        return .init(client: client, projectURL: url, authStorage: storage, transport: transport)
    }

    static func stubTransport() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubbedURLProtocol.self] + (configuration.protocolClasses ?? []).filter { $0 == BlockGoogleURLProtocol.self }
        return URLSession(configuration: configuration)
    }

    /// Writes a session for `userID` where the SDK keeps it (as a sign-in would).
    static func storeSession(for userID: String, in storage: any AuthLocalStorage, expiresIn: TimeInterval = 3600) {
        let user = User(id: UUID(uuidString: userID)!, appMetadata: [:], userMetadata: [:], aud: "authenticated",
                        createdAt: Date(), updatedAt: Date())
        let session = Session(accessToken: "token-of-\(userID)", tokenType: "bearer", expiresIn: expiresIn,
                              expiresAt: Date().addingTimeInterval(expiresIn).timeIntervalSince1970,
                              refreshToken: "refresh-\(userID)", user: user)
        try? storage.store(key: "sb-test-ref-auth-token", value: JSONEncoder().encode(session))
    }
}

// MARK: - A session the app doesn't have open

/// The SDK keeps its session in the keychain, which outlives the app's own record of who is
/// signed in (a reinstall, a sign-out that never reached it). Such a session is never used:
/// nothing goes out as that user while the app shows a guest or someone else.
final class ForeignSessionTests: XCTestCase {
    static let previous = "aaaaaaaa-1111-4222-8333-444455556666"
    static let current = "6f1c0a2e-1111-4222-8333-444455556666"

    override func tearDown() {
        StubbedURLProtocol.handler = nil
        super.tearDown()
    }

    private func log() -> RequestLog {
        let seen = RequestLog()
        StubbedURLProtocol.handler = { request in
            seen.append(request)
            return (200, Data("[]".utf8))
        }
        return seen
    }

    private func assertNothingWentAs(_ userID: String, _ seen: RequestLog, file: StaticString = #filePath, line: UInt = #line) {
        for request in seen.all {
            let authorization = request.value(forHTTPHeaderField: "Authorization") ?? ""
            XCTAssertFalse(authorization.contains(userID), "\(request.url?.absoluteString ?? "") went as \(userID)", file: file, line: line)
        }
    }

    /// Guest on screen (or another account), the previous account's session in the keychain.
    func testNothingGoesOutAsALeftoverSession() async throws {
        for appAccount in [nil, Self.current] {
            let seen = log()
            let backend = SupabaseBackend(connection: SyncWritePathTests.connection(sessionFor: Self.previous), appAccountID: { appAccount })

            if case .foreign = await backend.sessionOwner() {} else { XCTFail("a session the app doesn't have open is foreign") }
            let caller = await backend.caller()
            XCTAssertNil(caller, "the Google proxy goes with nobody's token")
            let token = await backend.accessToken()
            XCTAssertNil(token)
            do {
                try await backend.postTrafficReport(kind: "Hazard", latitude: 40.7, longitude: -73.9)
                XCTFail("no report filed as the previous account")
            } catch SyncError.accountChanged {}
            do {
                _ = try await backend.appMessagesData()
                XCTFail("no messages fetched as the previous account")
            } catch SyncError.accountChanged {}
            do {
                _ = try await backend.trafficReports(minLatitude: 40, maxLatitude: 41, minLongitude: -74, maxLongitude: -73, since: Date())
                XCTFail("no reports read as the previous account")
            } catch SyncError.accountChanged {}
            try await backend.markMessageRead(UUID())
            if let appAccount {
                do {
                    _ = try await backend.pull(for: Account(id: appAccount, provider: .apple))
                    XCTFail("no sync with someone else's session")
                } catch SyncError.accountChanged {}
            }
            XCTAssertEqual(seen.count, 0, "not one request while the session is someone else's")

            // Feedback written by the previous account isn't sent at all: not as anyone else, and
            // not anonymously. Neither is a report whose writer wasn't recorded.
            var theirs = FeedbackReport(kind: .bug, message: "hi")
            theirs.accountID = Self.previous
            var unknown = FeedbackReport(kind: .bug, message: "hi")
            unknown.writerRecorded = nil
            for report in [theirs, unknown] {
                do {
                    try await backend.sendFeedback(report)
                    XCTFail("not sent")
                } catch SyncError.accountChanged {}
            }
            XCTAssertEqual(seen.count, 0)
            // Written signed out: goes, as nobody.
            try await backend.sendFeedback(FeedbackReport(kind: .bug, message: "hi"))
            XCTAssertEqual(seen.count, 1)
            for request in seen.all {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer anon-key")
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.bodyData)) as? [String: Any])
                XCTAssertTrue(body["user_id"] == nil || body["user_id"] is NSNull, "attributed to nobody")
            }
        }
    }

    /// At launch the leftover session is removed from this device; then requests go signed out.
    func testLaunchDropsALeftoverSession() async throws {
        let seen = log()
        let connection = SyncWritePathTests.connection(sessionFor: Self.previous)
        let backend = SupabaseBackend(connection: connection, appAccountID: { nil })
        await backend.endSessionNotOwned(by: nil)
        XCTAssertNil(connection.client.auth.currentSession)
        XCTAssertEqual(seen.count, 0, "dropped from storage: not even a /logout carries its token")
        if case .none = await backend.sessionOwner() {} else { XCTFail("no session left") }
        _ = try await backend.appMessagesData()
        XCTAssertGreaterThan(seen.count, 0)
        assertNothingWentAs(Self.previous, seen)
        let messages = seen.all.first { $0.url?.path == "/rest/v1/app_messages" }
        XCTAssertEqual(messages?.value(forHTTPHeaderField: "Authorization"), "Bearer anon-key", "signed out: the public key only")
    }

    /// The SDK reads its session again when a request is sent. A sign-in finishing between the
    /// check and the send must not put its token on a request authorized for someone else.
    func testTheBearerIsFixedWhenTheRequestIsAuthorized() async throws {
        let seen = log()
        // Guest checked, then Bob's sign-in lands before the request goes.
        let guest = SyncWritePathTests.connection()
        let asGuest = SupabaseBackend(connection: guest, appAccountID: { nil }, afterAuthorization: {
            SyncWritePathTests.storeSession(for: Self.previous, in: guest.authStorage)
        })
        _ = try await asGuest.appMessagesData()
        XCTAssertEqual(guest.client.auth.currentSession?.user.id.uuidString.lowercased(), Self.previous, "the swap happened")
        XCTAssertEqual(seen.all.last?.value(forHTTPHeaderField: "Authorization"), "Bearer anon-key")

        // Signed in as the current account, someone else's session replaces it mid-way.
        let mine = SyncWritePathTests.connection(sessionFor: Self.current)
        let asMe = SupabaseBackend(connection: mine, appAccountID: { Self.current }, afterAuthorization: {
            SyncWritePathTests.storeSession(for: Self.previous, in: mine.authStorage)
        })
        try await asMe.postTrafficReport(kind: "Hazard", latitude: 40.7, longitude: -73.9)
        XCTAssertEqual(seen.all.last?.value(forHTTPHeaderField: "Authorization"), "Bearer token-of-\(Self.current)")
        assertNothingWentAs(Self.previous, seen)
    }

    /// Offline with an expired token: requests fail as the network error, never as "signed out"
    /// or signed out, and the session isn't taken for ended.
    func testAnOfflineRefreshIsANetworkErrorNotASignOut() async throws {
        let seen = RequestLog()
        StubbedURLProtocol.handler = { request in
            seen.append(request)
            return request.url?.path.hasPrefix("/auth/") == true ? (-1, Data()) : (200, Data("[]".utf8))
        }
        let connection = SyncWritePathTests.connection(sessionFor: Self.current, expiresIn: -60)
        let backend = SupabaseBackend(connection: connection, appAccountID: { Self.current })
        if case .unavailable = await backend.sessionOwner() {} else { XCTFail("the open account's session, unrefreshed") }
        do {
            _ = try await backend.appMessagesData()
            XCTFail("not sent signed out")
        } catch is URLError {}
        do {
            try await backend.postTrafficReport(kind: "Hazard", latitude: 40.7, longitude: -73.9)
            XCTFail("offline")
        } catch is URLError {}
        let caller = await backend.caller()
        XCTAssertEqual(caller?.token, "token-of-\(Self.current)", "the proxy refuses it as expired; it isn't dropped to signed out")
        let state = await backend.sessionState(for: Account(id: Self.current, provider: .apple))
        XCTAssertEqual(state, .unknown)
        XCTAssertNotNil(connection.client.auth.currentSession)
        XCTAssertFalse(seen.all.contains { $0.url?.path.hasPrefix("/rest/") == true })
    }

    /// Before the first unlock the keychain reads as empty: that's not an ended session.
    func testALockedKeychainIsNotAnEndedSession() async {
        let backend = SupabaseBackend(connection: SyncWritePathTests.connection(), appAccountID: { Self.current },
                                      protectedDataAvailable: { false })
        let state = await backend.sessionState(for: Account(id: Self.current, provider: .apple))
        XCTAssertEqual(state, .unknown)
    }

    /// Feedback goes as the account that wrote it, only while that account is open.
    func testFeedbackGoesAsItsWriterOnly() async throws {
        let seen = log()
        let backend = SupabaseBackend(connection: SyncWritePathTests.connection(sessionFor: Self.current), appAccountID: { Self.current })
        var mine = FeedbackReport(kind: .bug, message: "mine")
        mine.accountID = Self.current.uppercased()
        try await backend.sendFeedback(mine)
        var request = try XCTUnwrap(seen.all.last)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token-of-\(Self.current)")
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.bodyData)) as? [String: Any])
        XCTAssertEqual((body["user_id"] as? String)?.lowercased(), Self.current)

        var queuedEarlier = FeedbackReport(kind: .bug, message: "written signed out")
        queuedEarlier.accountID = nil
        try await backend.sendFeedback(queuedEarlier)
        request = try XCTUnwrap(seen.all.last)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer anon-key", "never as whoever is signed in now")
        body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.bodyData)) as? [String: Any])
        XCTAssertTrue(body["user_id"] == nil || body["user_id"] is NSNull)
    }

    /// A cold launch with the production auth options (`SupabaseBackend.makeConnection`: the
    /// SDK refreshes on its own, and its client listens for auth changes from construction):
    /// an expired session someone else left in the keychain is never refreshed or sent, before
    /// or after the launch check, which then removes it. The control, the open account's own
    /// expired session, is refreshed by the same setup: the silence means something.
    @MainActor
    func testAColdLaunchNeverRefreshesSomeoneElsesExpiredSession() async throws {
        let key = "sb-test-ref-auth-token"
        func launch(storedFor user: String, open: String?, log: RequestLog) -> (SupabaseBackend, MemoryAuthStorage, SupabaseBackend.Connection) {
            StubbedURLProtocol.handler = { request in
                log.append(request)
                return request.url?.path.hasPrefix("/auth/") == true ? (-1, Data()) : (200, Data("[]".utf8))
            }
            let inner = MemoryAuthStorage()
            SyncWritePathTests.storeSession(for: user, in: inner, expiresIn: -60)
            let connection = SupabaseBackend.makeConnection(
                url: URL(string: "https://test-ref.supabase.co")!, anonKey: "anon-key",
                storage: OwnedSessionStorage(inner: inner, owner: { open }), transport: SyncWritePathTests.stubTransport())
            return (SupabaseBackend(connection: connection, appAccountID: { open }), inner, connection)
        }

        for open in [Self.current, nil] as [String?] {
            let seen = RequestLog()
            let (backend, inner, connection) = launch(storedFor: Self.previous, open: open, log: seen)
            // The app comes to the foreground (the SDK starts refreshing) and runs as usual.
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            try await Task.sleep(for: .milliseconds(300))
            if case .none = await backend.sessionOwner() {} else { XCTFail("someone else's session is not seen") }
            XCTAssertNil(connection.client.auth.currentSession)
            _ = try await backend.appMessagesData()
            let caller = await backend.caller()
            XCTAssertNil(caller)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertFalse(seen.all.contains { $0.url?.path.hasPrefix("/auth/") == true }, "never refreshed (open: \(open ?? "guest"))")
            assertNothingWentAs(Self.previous, seen)
            XCTAssertTrue(seen.all.contains { $0.url?.path.hasPrefix("/rest/") == true }, "the app's own requests went, as nobody")

            await backend.endSessionNotOwned(by: open)
            XCTAssertNil(try inner.retrieve(key: key), "the launch check removes it")
            XCTAssertFalse(seen.all.contains { $0.url?.path.hasPrefix("/auth/") == true }, "without a /logout either")
        }

        // Control: the open account's own expired session is visible and refreshed.
        let seen = RequestLog()
        let (backend, inner, connection) = launch(storedFor: Self.current, open: Self.current, log: seen)
        if case .unavailable = await backend.sessionOwner() {} else { XCTFail("its own session, offline") }
        XCTAssertTrue(seen.all.contains { $0.url?.path.hasPrefix("/auth/v1/token") == true }, "the same setup does refresh")
        await backend.endSessionNotOwned(by: Self.current)
        XCTAssertNotNil(try inner.retrieve(key: key), "the owner's session stays")
        await connection.client.auth.stopAutoRefresh()
        StubbedURLProtocol.handler = nil
    }

    /// What `OwnedSessionStorage` shows the SDK: the open account's session, or one this run
    /// stored (a sign-in); never one left by someone else, which stays in the keychain until
    /// the launch check removes it.
    func testTheSDKSeesOnlyTheOpenAccountsOrItsOwnSession() throws {
        let key = "sb-test-ref-auth-token"
        let inner = MemoryAuthStorage()
        let open = AccountIDBox(nil)
        let storage = OwnedSessionStorage(inner: inner, owner: { open.id })
        SyncWritePathTests.storeSession(for: Self.previous, in: inner)
        open.id = Self.current
        XCTAssertNil(try storage.retrieve(key: key), "someone else's")
        XCTAssertNotNil(try inner.retrieve(key: key), "hidden, not deleted")
        open.id = Self.previous.uppercased()
        XCTAssertNotNil(try storage.retrieve(key: key), "the open account's")
        open.id = nil
        XCTAssertNil(try storage.retrieve(key: key), "signed out: nobody's is shown")

        // A sign-in in this run stores its session before the app records the account.
        SyncWritePathTests.storeSession(for: Self.current, in: storage)
        XCTAssertNotNil(try storage.retrieve(key: key))
        try storage.remove(key: key)
        SyncWritePathTests.storeSession(for: Self.previous, in: inner)
        XCTAssertNil(try storage.retrieve(key: key), "removed: back to the owner check")

        // Not a session: passed through.
        try inner.store(key: "sb-test-ref-auth-token-code-verifier", value: Data(#""abc""#.utf8))
        XCTAssertNotNil(try storage.retrieve(key: "sb-test-ref-auth-token-code-verifier"))
    }

    /// The two keys the SDK reads a session from are judged one by one: the open account's
    /// session under one stays when the other holds someone else's, either way round.
    func testLeftoverSessionsAreRemovedKeyByKey() async throws {
        let key = "sb-test-ref-auth-token", legacy = SupabaseBackend.legacySessionKey
        func legacyEntry(for user: String) throws -> Data {
            let scratch = MemoryAuthStorage()
            SyncWritePathTests.storeSession(for: user, in: scratch)
            let session = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(scratch.retrieve(key: key))))
            return try JSONSerialization.data(withJSONObject: ["session": session, "expirationDate": 0])
        }
        let seen = log()

        // Current key: the open account's. Legacy key: the previous account's.
        var connection = SyncWritePathTests.connection(sessionFor: Self.current)
        try connection.rawStorage.store(key: legacy, value: legacyEntry(for: Self.previous))
        var backend = SupabaseBackend(connection: connection, appAccountID: { Self.current })
        await backend.endSessionNotOwned(by: Self.current)
        XCTAssertNotNil(try connection.rawStorage.retrieve(key: key), "the open account's session stays")
        XCTAssertNil(try connection.rawStorage.retrieve(key: legacy), "the other account's goes")

        // The other way round.
        connection = SyncWritePathTests.connection(sessionFor: Self.previous)
        try connection.rawStorage.store(key: legacy, value: legacyEntry(for: Self.current))
        backend = SupabaseBackend(connection: connection, appAccountID: { Self.current })
        await backend.endSessionNotOwned(by: Self.current)
        XCTAssertNil(try connection.rawStorage.retrieve(key: key))
        XCTAssertNotNil(try connection.rawStorage.retrieve(key: legacy))

        // Signed out: both go; an unreadable entry can't be shown to be anyone's, so it goes too.
        try connection.rawStorage.store(key: key, value: Data("not a session".utf8))
        await backend.endSessionNotOwned(by: nil)
        XCTAssertNil(try connection.rawStorage.retrieve(key: key))
        XCTAssertNil(try connection.rawStorage.retrieve(key: legacy))
        XCTAssertEqual(seen.count, 0, "storage only, no requests")
    }

    /// A connection whose session storage the test controls, apart from the SDK client's own
    /// (so nothing but the code under test reads it).
    private func hookedConnection(_ storage: HookedAuthStorage) -> SupabaseBackend.Connection {
        let base = SyncWritePathTests.connection()
        return .init(client: base.client, projectURL: base.projectURL, authStorage: storage, rawStorage: storage,
                     transport: base.transport)
    }

    func testAbsentKeychainItemsSettleReconciliationAndEndTheSession() async throws {
        XCTAssertNil(try SessionKeychainStorage.readResult(status: errSecItemNotFound, value: nil))
        XCTAssertThrowsError(try SessionKeychainStorage.readResult(status: errSecInteractionNotAllowed, value: nil))
        let raw = HookedAuthStorage()
        raw.reportKeychainMisses = true
        let connection = hookedConnection(raw)
        let key = connection.sessionKey
        try raw.store(key: key, value: Data([1, 2]))
        let backend = SupabaseBackend(connection: connection, appAccountID: { Self.current })
        let settled = await backend.endSessionNotOwned(by: Self.current)
        XCTAssertTrue(settled, "the missing legacy item does not keep cleanup pending")
        XCTAssertNil(try raw.retrieve(key: key))
        let state = await backend.sessionState(for: Account(id: Self.current, provider: .apple))
        XCTAssertEqual(state, .ended)
    }

    /// A keychain that can't be read (locked before the first unlock, or failing) is not "no
    /// session": the check says it didn't settle, removes nothing, and settles once it can read.
    func testAnUnreadableKeychainLeavesTheCheckUnsettled() async throws {
        let key = "sb-test-ref-auth-token"
        let storage = HookedAuthStorage()
        SyncWritePathTests.storeSession(for: Self.previous, in: storage.inner)
        let backend = SupabaseBackend(connection: hookedConnection(storage), appAccountID: { Self.current })
        storage.failReads = true
        let unsettled = await backend.endSessionNotOwned(by: Self.current)
        XCTAssertFalse(unsettled)
        let state = await backend.sessionState(for: Account(id: Self.current, provider: .apple))
        XCTAssertEqual(state, .unknown)
        XCTAssertNotNil(try storage.inner.retrieve(key: key), "nothing removed on a failed read")
        storage.failReads = false
        let settled = await backend.endSessionNotOwned(by: Self.current)
        XCTAssertTrue(settled)
        XCTAssertNil(try storage.inner.retrieve(key: key))
    }

    /// A session stored between the check's read and its removal (a sign-in landing) is left
    /// alone, and the check reports it didn't settle.
    func testASessionStoredDuringTheCheckIsNotRemoved() async throws {
        let key = "sb-test-ref-auth-token"
        let storage = HookedAuthStorage()
        SyncWritePathTests.storeSession(for: Self.previous, in: storage.inner)
        storage.afterRead = { readKey in
            guard readKey == key else { return false }
            SyncWritePathTests.storeSession(for: Self.current, in: storage.inner)
            return true
        }
        let backend = SupabaseBackend(connection: hookedConnection(storage), appAccountID: { nil })
        let settled = await backend.endSessionNotOwned(by: nil)
        XCTAssertFalse(settled)
        let stored = try XCTUnwrap(storage.inner.retrieve(key: key))
        XCTAssertEqual(OwnedSessionStorage.userID(in: stored)?.lowercased(), Self.current, "the new sign-in's session stays")

        // Behind the app's storage the compare and the removal are one step against the SDK's writes.
        let inner = MemoryAuthStorage()
        let owned = OwnedSessionStorage(inner: inner, owner: { nil })
        SyncWritePathTests.storeSession(for: Self.previous, in: inner)
        let checked = try XCTUnwrap(inner.retrieve(key: key))
        SyncWritePathTests.storeSession(for: Self.current, in: owned)
        XCTAssertFalse(owned.removeIfUnchanged(key: key, expected: checked))
        XCTAssertNotNil(try inner.retrieve(key: key))
        let now = try XCTUnwrap(inner.retrieve(key: key))
        XCTAssertTrue(owned.removeIfUnchanged(key: key, expected: now))
        XCTAssertNil(try inner.retrieve(key: key))
    }

    /// The open account's own session is kept, and used.
    func testTheOpenAccountsSessionIsKept() async throws {
        let seen = log()
        let connection = SyncWritePathTests.connection(sessionFor: Self.current)
        let backend = SupabaseBackend(connection: connection, appAccountID: { Self.current.uppercased() })
        await backend.endSessionNotOwned(by: Self.current.uppercased())
        XCTAssertNotNil(connection.client.auth.currentSession)
        let caller = await backend.caller()
        XCTAssertEqual(caller?.userID, Self.current)
        try await backend.postTrafficReport(kind: "Hazard", latitude: 40.7, longitude: -73.9)
        let report = try XCTUnwrap(seen.all.first { $0.url?.path == "/rest/v1/traffic_reports" })
        XCTAssertEqual(report.value(forHTTPHeaderField: "Authorization"), "Bearer token-of-\(Self.current)")
        let state = await backend.sessionState(for: Account(id: Self.current, provider: .apple))
        XCTAssertEqual(state, .current)
    }

    /// Signed out elsewhere (or deleted): the SDK holds no session, so the account's is over.
    func testASessionGoneFromTheSDKIsEnded() async {
        let backend = SupabaseBackend(connection: SyncWritePathTests.connection(), appAccountID: { Self.current })
        let none = await backend.sessionState(for: Account(id: Self.current, provider: .apple))
        XCTAssertEqual(none, .ended)
        let other = SupabaseBackend(connection: SyncWritePathTests.connection(sessionFor: Self.previous), appAccountID: { Self.current })
        let foreign = await other.sessionState(for: Account(id: Self.current, provider: .apple))
        XCTAssertEqual(foreign, .ended)
        let unconfigured = await SupabaseBackend(connection: nil, appAccountID: { Self.current }).sessionState(for: Account(id: Self.current, provider: .apple))
        XCTAssertEqual(unconfigured, .unknown)
    }

    /// Traffic reports from a masked view (zeros for everyone else), an unmasked table, or a
    /// project that refused the reporter column: only the caller's own are marked theirs.
    func testTrafficReportsAreReadMaskedUnmaskedOrWithoutTheReporter() async throws {
        let me = Self.current
        let mine = "11111111-0000-4000-8000-000000000001", masked = "11111111-0000-4000-8000-000000000002"
        let unmasked = "11111111-0000-4000-8000-000000000003"
        func row(_ id: String, _ reporter: String?) -> String {
            let who = reporter.map { #""user_id":"\#($0)","# } ?? ""
            return #"{"id":"\#(id)",\#(who)"kind":"Hazard","latitude":40.7,"longitude":-73.9,"created_at":"2026-12-06T10:00:00Z"}"#
        }
        let backend = SupabaseBackend(connection: SyncWritePathTests.connection(sessionFor: me), appAccountID: { me })
        func read() async throws -> [String: Bool] {
            let reports = try await backend.trafficReports(minLatitude: 40, maxLatitude: 41, minLongitude: -74, maxLongitude: -73, since: Date(timeIntervalSince1970: 0))
            return Dictionary(uniqueKeysWithValues: reports.map { ($0.id.uuidString.lowercased(), $0.isMine) })
        }

        StubbedURLProtocol.handler = { _ in
            (200, Data("[\(row(mine, me)),\(row(masked, "00000000-0000-0000-0000-000000000000")),\(row(unmasked, Self.previous))]".utf8))
        }
        let both = try await read()
        XCTAssertEqual(both, [mine: true, masked: false, unmasked: false])

        let probes = RequestLog()
        StubbedURLProtocol.handler = { request in
            if request.url?.query?.contains("reporter_count") == true {
                probes.append(request)
                return (400, Data(#"{"code":"42703","message":"unknown column reporter_count"}"#.utf8))
            }
            return (200, Data("[\(row(mine, me))]".utf8))
        }
        let legacy = try await read()
        XCTAssertEqual(legacy, [mine: true])
        let again = try await read()
        XCTAssertEqual(again, legacy)
        XCTAssertEqual(probes.count, 1)

        let selects = RequestLog()
        StubbedURLProtocol.handler = { request in
            selects.append(request)
            if request.url?.query?.contains("user_id") == true {
                return (401, Data(#"{"code":"42501","message":"permission denied for column user_id"}"#.utf8))
            }
            return (200, Data("[\(row(mine, nil))]".utf8))
        }
        let refused = try await read()
        XCTAssertEqual(refused, [mine: false], "without the column nothing is marked: the row is still shown")
        XCTAssertEqual(selects.count, 2, "asked once more without the column")
    }
}

// MARK: - File protection

final class FileProtectionSweepTests: XCTestCase {
    nonisolated(unsafe) private var flags: UserDefaults!
    nonisolated(unsafe) private var suite: String!

    override func setUp() {
        super.setUp()
        suite = "FileProtectionSweepTests-\(UUID().uuidString)"
        flags = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        flags.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testTheSweepCoversTheAppGroupAndAllOfLibrary() {
        let roots = FileProtection.appRoots()
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
        XCTAssertTrue(roots.contains { $0.standardizedFileURL == library?.standardizedFileURL },
                      "Library: Caches, Application Support and Preferences (each account's places)")
        if let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: NavigationWidgetDataStore.appGroupID) {
            XCTAssertTrue(roots.contains(group), "the widget's trip and Home")
        }
    }

    /// A folder the walk can't read leaves the sweep unfinished: it's tried again, and only
    /// launches with the files readable count towards giving up.
    func testAnUnreadableFolderIsRetriedNotMarkedDone() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("sweep-\(UUID().uuidString)")
        let locked = root.appendingPathComponent("locked", isDirectory: true)
        try fm.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: locked.appendingPathComponent("trip.json"))
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? fm.removeItem(at: root)
        }

        let report = FileProtection.protectTree(at: [root])
        XCTAssertFalse(report.complete)
        XCTAssertTrue(report.unreadable.contains { $0.lastPathComponent == "locked" }, "\(report.unreadable)")

        XCTAssertFalse(FileProtection.sweep(flags: flags, roots: [root], dataAvailable: false))
        XCTAssertEqual(flags.integer(forKey: FileProtection.attemptsKey), 0, "before the first unlock: not an attempt")
        XCTAssertFalse(FileProtection.sweep(flags: flags, roots: [root], dataAvailable: true))
        XCTAssertEqual(flags.integer(forKey: FileProtection.attemptsKey), 1)
        XCTAssertFalse(flags.bool(forKey: FileProtection.migrationFlag), "not marked done")

        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        XCTAssertTrue(FileProtection.sweep(flags: flags, roots: [root], dataAvailable: true))
        XCTAssertTrue(flags.bool(forKey: FileProtection.migrationFlag))
        XCTAssertEqual(flags.integer(forKey: FileProtection.attemptsKey), 0)
    }
}

// MARK: - Helpers

/// Core Spotlight with its completions held until `complete()`, one at a time, in order.
final class HeldIndex: SpotlightIndexer.Index, @unchecked Sendable {
    private let lock = NSLock()
    private var _log: [String] = []
    private var pending: [@Sendable (Error?) -> Void] = []

    var log: [String] {
        get { lock.withLock { _log } }
        set { lock.withLock { _log = newValue } }
    }

    func deleteDomain(_ domain: String, completion: @escaping @Sendable (Error?) -> Void) {
        lock.withLock {
            _log.append("delete")
            pending.append(completion)
        }
    }

    func index(_ items: [CSSearchableItem], completion: @escaping @Sendable (Error?) -> Void) {
        let titles = items.compactMap(\.attributeSet.title).joined(separator: ",")
        lock.withLock {
            _log.append("index \(titles)")
            pending.append(completion)
        }
    }

    func complete() {
        let next = lock.withLock { pending.isEmpty ? nil : pending.removeFirst() }
        next?(nil)
    }
}

/// Tower's messages endpoint, answered by hand.
@MainActor
final class MessageGate {
    private var continuations: [CheckedContinuation<Data, Error>] = []
    var waiting: Int { continuations.count }

    func next() async throws -> Data {
        try await withCheckedThrowingContinuation { continuations.append($0) }
    }

    func answer(_ data: Data) {
        guard !continuations.isEmpty else { return }
        continuations.removeFirst().resume(returning: data)
    }
}

final class Box<Value>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
}

final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    func append(_ r: URLRequest) { lock.withLock { requests.append(r) } }
    var count: Int { lock.withLock { requests.count } }
    var first: URLRequest? { lock.withLock { requests.first } }
    var all: [URLRequest] { lock.withLock { requests } }
}

final class AccountIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    init(_ id: String?) { value = id }
    var id: String? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// Session storage a test can make fail, or change right after a read.
final class HookedAuthStorage: AuthLocalStorage, @unchecked Sendable {
    let inner = MemoryAuthStorage()
    var failReads = false
    var reportKeychainMisses = false
    /// Runs after a read with its key; returns true once it has done its job (then it's removed).
    var afterRead: ((String) -> Bool)?
    func store(key: String, value: Data) throws { try inner.store(key: key, value: value) }
    func retrieve(key: String) throws -> Data? {
        if failReads { throw NSError(domain: NSOSStatusErrorDomain, code: -25308) } // errSecInteractionNotAllowed
        let data = try inner.retrieve(key: key)
        if let hook = afterRead, hook(key) { afterRead = nil }
        if data == nil, reportKeychainMisses {
            return try SessionKeychainStorage.readResult(status: errSecItemNotFound, value: nil)
        }
        return data
    }
    func remove(key: String) throws { try inner.remove(key: key) }
}

final class MemoryAuthStorage: AuthLocalStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    func store(key: String, value: Data) throws { lock.withLock { items[key] = value } }
    func retrieve(key: String) throws -> Data? { lock.withLock { items[key] } }
    func remove(key: String) throws { lock.withLock { items[key] = nil } }
}

extension URLRequest {
    /// The body, whether it was set as data or as a stream (URLProtocol sees the stream).
    var bodyData: Data? {
        if let httpBody { return httpBody }
        guard let stream = httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

/// The proxy's photo route: a 302 to Google's image host (or `proxyStatus`), then the image
/// host's answer (`imageStatus`).
final class RedirectingURLProtocol: URLProtocol {
    nonisolated(unsafe) static var proxyStatus = 302
    nonisolated(unsafe) static var imageStatus = 200
    nonisolated(unsafe) static var imageRequestAuthorization: [String?] = []

    static func reset() {
        proxyStatus = 302
        imageStatus = 200
        imageRequestAuthorization = []
    }

    override class func canInit(with request: URLRequest) -> Bool {
        ["test-ref.supabase.co", "lh3.googleusercontent.com"].contains(request.url?.host() ?? "")
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        if url.host() == "lh3.googleusercontent.com" {
            Self.imageRequestAuthorization.append(request.value(forHTTPHeaderField: "Authorization"))
            let response = HTTPURLResponse(url: url, statusCode: Self.imageStatus, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("img".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if Self.proxyStatus == 302 {
            let target = URL(string: "https://lh3.googleusercontent.com/p/abc=s800")!
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": target.absoluteString])!
            var next = URLRequest(url: target)
            next.allHTTPHeaderFields = request.allHTTPHeaderFields
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: Self.proxyStatus, httpVersion: nil, headerFields: ["Retry-After": "600"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"limit":"global"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
