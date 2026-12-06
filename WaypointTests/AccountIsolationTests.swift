import CoreSpotlight
import Supabase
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
    }

    private func rig(backend: StubBackend, signedIn account: Account?) -> Rig {
        let guest = MemoryKV(), accounts = MemoryKV()
        let location = UserDataLocation(guest: guest, accounts: accounts)
        let accountStore = AccountStore(store: MemoryKV())
        if let account { accountStore.signIn(account) }
        let scope = UserDataScope.scope(for: account)
        let favorites = FavoritesStore(location: location, scope: scope, followsAccount: true)
        let recents = RecentSearchesStore(location: location, scope: scope, followsAccount: true)
        let coordinator = SyncCoordinator(favoritesStore: favorites, recentsStore: recents, accountStore: accountStore,
                                          backend: backend, baseDefaults: flags, location: location, clearWidget: {})
        return Rig(coordinator: coordinator, favorites: favorites, recents: recents, accountStore: accountStore,
                   guest: guest, accounts: accounts, location: location)
    }

    private func settle(_ coordinator: SyncCoordinator) async {
        for _ in 0..<200 {
            if await coordinator.sync() { return }
            await Task.yield()
        }
        XCTFail("sync never completed")
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<2000 where !condition() { await Task.yield() }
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
        let trip = NavigationWidgetDataStore.TripSnapshot(destinationName: "Alice's office", arrivalDate: .now.addingTimeInterval(600), remainingMinutes: 10)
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
    func testTheAppHoldsNoMTAKeyAndAsksTheProxy() throws {
        XCTAssertNil(Bundle.main.object(forInfoDictionaryKey: "MTA_BUS_TIME_API_KEY"))
        let request = try GoogleProxy.test.busArrivalsRequest(line: "B43", stopID: "MTA_305287", bearer: nil)
        XCTAssertEqual(request.url?.absoluteString, "https://test-ref.supabase.co/functions/v1/google/mta/bus-arrivals")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apikey"), "anon-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-kova-platform"), "ios")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: AnyHashable])
        XCTAssertEqual(body, ["line": "B43", "stopId": "MTA_305287", "maxVisits": 4], "the contract's fields only: no key")
        XCTAssertNil(request.url?.query)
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
/// revision pulled, moves the revision on, and an empty reply is a conflict.
final class SyncWritePathTests: XCTestCase {
    override func tearDown() {
        StubbedURLProtocol.handler = nil
        super.tearDown()
    }

    func testThePushIsConditionalAndMovesTheRevisionOn() async throws {
        let seen = RequestLog()
        let revision = "2026-12-06T04:40:14.123456Z"
        StubbedURLProtocol.handler = { request in
            seen.append(request)
            let replaced = seen.count == 1
            return (200, Data((replaced ? #"[{"user_id":"u1"}]"# : "[]").utf8))
        }
        let backend = SupabaseBackend(client: Self.client())
        let account = Account(id: "u1", provider: .apple)
        let snapshot = SyncSnapshot(favorites: [], recents: [], updatedAt: Date(timeIntervalSince1970: 0), revision: revision)

        try await backend.push(snapshot, for: account)
        let request = try XCTUnwrap(seen.first)
        XCTAssertEqual(request.httpMethod, "PATCH")
        let query = try XCTUnwrap(request.url?.query(percentEncoded: false))
        XCTAssertTrue(query.contains("user_id=eq.u1"), query)
        XCTAssertTrue(query.contains("updated_at=eq.\(revision)"), query)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.bodyData)) as? [String: Any])
        let written = try XCTUnwrap(body["updated_at"] as? String)
        // The SDK writes UTC without a zone ("…T04:40:14.125"), which Postgres reads as UTC.
        let zoned = written.hasSuffix("Z") || written.dropFirst(19).contains(where: { $0 == "+" || $0 == "-" }) ? written : written + "Z"
        let writtenDate = try XCTUnwrap(Formatters.iso8601FractionalSeconds.date(from: zoned) ?? Formatters.iso8601.date(from: zoned), "updated_at \(written)")
        XCTAssertGreaterThan(writtenDate, try XCTUnwrap(SupabaseBackend.revisionDate(revision)),
                             "a slow clock still writes after the revision it replaces")
        let exact = try XCTUnwrap(SupabaseBackend.revisionDate("2026-12-06T04:40:14.123Z")).addingTimeInterval(0.000456)
        XCTAssertGreaterThan(writtenDate, exact, "after the revision's microseconds too")

        do {
            try await backend.push(snapshot, for: account)
            XCTFail("expected a conflict")
        } catch SyncError.conflict {}
    }

    func testDeletionRefusesASessionThatIsntTheAccount() async throws {
        let seen = RequestLog()
        StubbedURLProtocol.handler = { request in
            seen.append(request)
            return (500, Data())
        }
        let backend = SupabaseBackend(client: Self.client())
        do {
            try await backend.deleteAccount(userID: "u1")
            XCTFail("no session: nothing may be deleted")
        } catch {}
        XCTAssertEqual(seen.count, 0, "delete_my_account was never called")
    }

    private static func client() -> SupabaseClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubbedURLProtocol.self] + (configuration.protocolClasses ?? []).filter { $0 == BlockGoogleURLProtocol.self }
        return SupabaseClient(
            supabaseURL: URL(string: "https://test-ref.supabase.co")!,
            supabaseKey: "anon-key",
            options: SupabaseClientOptions(auth: .init(storage: MemoryAuthStorage(), emitLocalSessionAsInitialSession: true),
                                           global: .init(session: URLSession(configuration: configuration)))
        )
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
