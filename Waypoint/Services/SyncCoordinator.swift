import AuthenticationServices
import Foundation
import Observation
import UIKit

/// Wires an account to `FavoritesStore`/`RecentSearchesStore` and a backend, keeping them in sync.
///
/// Every sync is one serialized pass: pull the server's snapshot, three-way merge it with this
/// device's data against the snapshot this device last agreed on with the server (see
/// `SyncSnapshot.merged`), apply the result locally, and push it back if the server's copy is out
/// of date. A pass runs at sign-in, on launch, whenever the app comes back to the foreground, and
/// (debounced) after local edits — so an edit made on another device is merged in rather than
/// overwritten by this device's next push.
@Observable
@MainActor
final class SyncCoordinator {
    enum Status: Equatable {
        case idle
        case syncing
        case error(String)
    }

    private(set) var status: Status = .idle

    var account: Account? { accountStore.account }
    var isSignedIn: Bool { accountStore.isSignedIn }
    var isBackendConfigured: Bool { backend.isConfigured }

    private let accountStore: AccountStore
    private let backend: any AccountBackend
    private let favoritesStore: FavoritesStore
    private let recentsStore: RecentSearchesStore

    private var pushTask: Task<Void, Never>?
    private let pushDebounce: Duration = .seconds(2)
    /// True while a pass is running; `needsAnotherPass` records edits that arrived during it.
    private(set) var isSyncing = false
    private var needsAnotherPass = false
    /// Per-device, so plain `UserDefaults` — the base must not ride iCloud to the user's other
    /// devices, or every device would share one idea of "what I last saw".
    private let baseDefaults: UserDefaults
    private var foregroundObserver: NSObjectProtocol?
    private var protectedDataObserver: NSObjectProtocol?

    /// Device storage the account flows touch, injectable for tests.
    private let guestSnapshot: () -> SyncSnapshot
    private let removeFromGuest: (SyncSnapshot) -> Void
    private let clearAccountData: (String) -> Void
    /// The account's parked-car pin, cleared even when its places are held over a sign-out.
    private let clearParkedCar: (String) -> Void
    /// The feedback the account queued on this device (screenshots included), cleared at its
    /// sign-out and deletion even when its places are held: nothing it wrote is sent after.
    private let clearFeedback: (String) -> Void
    private let clearWidget: () -> Void
    /// A fresh Sign in with Apple authorization code, for the deletion to revoke Kova's Apple
    /// tokens with (`AppleSignIn.freshAuthorizationCode`; a stub in tests).
    private let appleAuthorizationCode: () async throws -> String
    /// Place cards, nearby lists, routes and photos looked up while someone had the phone open
    /// say where they've been: cleared at every account change, before it's over.
    private let clearPlaceData: () async -> Bool

    init(
        favoritesStore: FavoritesStore,
        recentsStore: RecentSearchesStore,
        accountStore: AccountStore = .shared,
        backend: any AccountBackend = SupabaseBackend.shared,
        baseDefaults: UserDefaults = .standard,
        location: UserDataLocation = .live,
        clearWidget: @escaping () -> Void = {
            NavigationWidgetDataStore.clearAll()
            // The resumable copy of a trip is the outgoing account's destination too.
            ActiveTripStore.shared.clear()
        },
        clearPlaceData: @escaping () async -> Bool = { await CacheMaintenance.clearPlaceData() },
        clearFeedback: @escaping (String) -> Void = { FeedbackQueue().purge(accountID: $0) },
        appleAuthorizationCode: @escaping () async throws -> String = { try await AppleSignIn.freshAuthorizationCode() }
    ) {
        self.favoritesStore = favoritesStore
        self.recentsStore = recentsStore
        self.accountStore = accountStore
        self.backend = backend
        self.baseDefaults = baseDefaults
        self.guestSnapshot = { UserDataVault.guestSnapshot(location: location) }
        self.removeFromGuest = { UserDataVault.removeFromGuest($0, location: location) }
        self.clearAccountData = {
            baseDefaults.removeObject(forKey: UserDataScope.account($0).key(PlaceCollections.key))
            UserDataVault.clearAccount($0, location: location, flags: baseDefaults)
            clearFeedback($0)
        }
        self.clearParkedCar = { UserDataVault.clearParkedCar($0, location: location) }
        self.clearFeedback = clearFeedback
        self.clearWidget = clearWidget
        self.appleAuthorizationCode = appleAuthorizationCode
        self.clearPlaceData = clearPlaceData

        favoritesStore.onChange = { [weak self] in self?.schedulePush() }
        recentsStore.onChange = { [weak self] in self?.schedulePush() }

        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sweepExpired()
                self.reconcileIfUnsettled()
                Task {
                    await self.purgePlaceCaches()
                    await self.sync()
                }
            }
        }
        // The keychain becomes readable after the first unlock: a launch check it blocked
        // runs again then.
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reconcileIfUnsettled()
                Task { await self?.purgePlaceCaches() }
            }
        }

        sweepExpired()
        if backend.isConfigured {
            // At launch: a session the SDK kept in the keychain for anyone but the account the
            // app has open (a reinstall, a sign-out that never reached the SDK) is dropped before
            // anything goes out with it. Sign-in, sign-out and deletion wait for this first, so
            // it can never remove the session a new sign-in just made. Then the open account syncs.
            startReconciliation()
            Task { [weak self] in
                guard let self else { return }
                await self.launchReconciled()
                if self.accountStore.isSignedIn { await self.sync() }
            }
        }
        Task { [weak self] in await self?.purgePlaceCaches() }
    }

    private var launchReconcile: Task<Void, Never>?
    private var reconciliationRequested = false
    private(set) var reconcileUnsettled = false

    private func reconcileIfUnsettled() {
        if launchReconcile != nil {
            reconciliationRequested = true
        } else if reconcileUnsettled, beginAccountChange() {
            startReconciliation(releasesAccountChange: true)
        }
    }

    private func startReconciliation(releasesAccountChange: Bool = false) {
        let backend = backend, openAccount = accountStore.account?.id
        launchReconcile = Task { [weak self] in
            while true {
                let settled = await backend.endSessionNotOwned(by: openAccount)
                guard let self else { return }
                self.reconcileUnsettled = !settled
                let shouldRetry = self.reconcileUnsettled && self.reconciliationRequested
                self.reconciliationRequested = false
                if !shouldRetry {
                    self.launchReconcile = nil
                    if releasesAccountChange { self.isChangingAccount = false }
                    return
                }
            }
        }
    }

    private func launchReconciled() async {
        await launchReconcile?.value
    }

    private func purgePlaceCaches() async {
        await accountStore.purgePlaceCaches(using: clearPlaceData)
    }

    /// The account's session ended outside the app (revoked, the account deleted on another
    /// device, a refresh the server refused): the app signs out here too, rather than failing
    /// every sync while still showing the account. Nobody chose to lose anything, so places that
    /// never reached the server are held on this device (in the account's own copy, which no
    /// one else's list reads) and sync when the account signs in again; with nothing unsynced
    /// the copy goes, as at any sign-out.
    private func sessionEnded(for account: Account) async {
        guard !isChangingAccount, accountStore.account?.id == account.id else { return }
        isChangingAccount = true
        defer { isChangingAccount = false }
        pushTask?.cancel()
        // Whatever the SDK still holds goes first, so nothing runs as anyone once the change
        // is announced.
        await backend.endSessionNotOwned(by: nil)
        guard accountStore.account?.id == account.id else { return }
        let holding = hasUnsyncedChanges(for: account)
        clearDeviceCopy(of: account, keepingPlaces: holding)
        GoogleAccountSignIn.signOut()
        status = .error(holding ? Self.sessionEndedHoldingMessage : Self.sessionEndedMessage)
        await purgePlaceCaches()
    }

    static let sessionEndedMessage = "You were signed out because your session ended. Sign in again to sync your places."
    static let sessionEndedHoldingMessage = "You were signed out because your session ended. Places you saved that hadn't synced are kept on this iPhone for 30 days and sync when you sign in again."

    /// Launch and every return to the foreground: an expired quarantine and held places past
    /// their 30 days are deleted.
    func sweepExpired(now: Date = Date()) {
        UserDataVault.expireHeld(except: accountStore.account?.id, flags: baseDefaults, now: now, clear: clearAccountData)
        refreshLegacyPlaces(now: now)
    }

    /// Whether the account's session ended outside the app (then it signs out here). Asked twice
    /// a moment apart: one empty read (the keychain mid-write, a refresh rotating the tokens) is
    /// not an ending. A locked keychain reads as `.unknown`, never `.ended`.
    private func sessionHasEnded(for account: Account) async -> Bool {
        guard await backend.sessionState(for: account) == .ended else { return false }
        try? await Task.sleep(for: .milliseconds(500))
        guard accountStore.account?.id == account.id, await backend.sessionState(for: account) == .ended else { return false }
        // During a sign-in, sign-out or deletion, that flow decides.
        await sessionEnded(for: account)
        return true
    }

    // MARK: - Account changes, one at a time

    /// True while a sign-in, sign-out or account deletion is under way. Another one waits its
    /// turn (refused), so a late reply to one can't act on the account the next one opened.
    private(set) var isChangingAccount = false

    private func beginAccountChange() -> Bool {
        guard !isChangingAccount else { return false }
        isChangingAccount = true
        return true
    }

    // MARK: - Sign-in

    /// The nonce for the Sign in with Apple request in flight (see `SignInNonce`).
    private var appleNonce: SignInNonce?

    /// Sets up a Sign in with Apple request: scopes, and the SHA-256 of a fresh nonce that Apple
    /// signs into the identity token. Call from `SignInWithAppleButton`'s request closure.
    func prepare(_ request: ASAuthorizationAppleIDRequest) {
        let nonce = SignInNonce.make()
        appleNonce = nonce
        request.requestedScopes = [.fullName, .email]
        request.nonce = nonce.hashed
    }

    func signIn(with authorization: ASAuthorization) async {
        let nonce = appleNonce
        appleNonce = nil
        guard
            let nonce,
            let localAccount = AppleSignIn.account(from: authorization),
            let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
            let tokenData = credential.identityToken,
            let idToken = String(data: tokenData, encoding: .utf8)
        else {
            status = .error("Apple didn't return a usable credential.")
            return
        }
        await finishSignIn(localAccount: localAccount) {
            try await self.backend.signInWithApple(idToken: idToken, nonce: nonce.raw)
        }
    }

    func signInWithGoogle(presenting viewController: UIViewController) async {
        let nonce = SignInNonce.make()
        do {
            let (idToken, accessToken, localAccount) = try await GoogleAccountSignIn.signIn(presenting: viewController, nonce: nonce)
            await finishSignIn(localAccount: localAccount) {
                try await self.backend.signInWithGoogle(idToken: idToken, accessToken: accessToken, nonce: nonce.raw)
            }
        } catch {
            status = .error(error.localizedDescription)
        }
    }

    /// Shared tail end of both sign-in flows. With a backend, the provider's token must turn
    /// into a Supabase session (Supabase checks the signature and the nonce); if it doesn't,
    /// nobody is signed in. A provider identity nobody verified is not an account. Only a build
    /// with no backend at all keeps a local-only identity, which has nothing to reach.
    private func finishSignIn(localAccount: Account, remote: () async throws -> Account) async {
        await launchReconciled()
        guard beginAccountChange() else {
            status = .error(SyncError.busy.localizedDescription)
            return
        }
        defer { isChangingAccount = false }
        let guest = guestSnapshot()
        guard backend.isConfigured else {
            clearWidget()
            accountStore.signIn(localAccount)
            offerGuestImport(guest)
            await purgePlaceCaches()
            return
        }
        status = .syncing
        do {
            var account = try await remote()
            // The backend only knows what the provider told *it*, which for Apple is often
            // nothing — name only ever comes down on the very first authorization, straight from
            // the credential, so the locally-mapped account is the more complete one to keep.
            account.displayName = localAccount.displayName
            // A trip left from signed-out use (the widget's copy and the resumable one) is not
            // the account's.
            clearWidget()
            accountStore.signIn(account)
            offerGuestImport(guest)
            await purgePlaceCaches()
            await sync()
        } catch {
            GoogleAccountSignIn.signOut()
            status = .error(error.localizedDescription)
        }
    }

    // MARK: - Guest places

    /// Guest favorites and recents on this device, offered once at sign-in. Nothing is merged
    /// into an account unless the person says so (`importGuestData()`).
    struct GuestImport: Equatable {
        let favorites: Int
        let recents: Int
    }

    private(set) var pendingGuestImport: GuestImport?
    private var guestToImport: SyncSnapshot?
    /// Guest places imported into an account, taken off the guest list only once the server
    /// holds them (see `importGuestData`). `afterRead` is `listReads` when they were imported:
    /// only a pass that read this device's lists after that (`read > afterRead`) holds them. A
    /// pass already running read the lists before, so what it agrees on lacks them; taking that
    /// as the answer would leave the guest copies and offer the conflict again. `spots`: the
    /// account favorite the import matched each guest copy it skipped at one spot to.
    private var pendingGuestRemoval: (accountID: String, imported: SyncSnapshot, afterRead: Int,
                                      spots: FavoritePlace.SpotMatches)?
    /// Counts the times a sync pass read this device's lists to merge them.
    private var listReads = 0

    func offerGuestImport(_ guest: SyncSnapshot) {
        guard !guest.favorites.isEmpty || !guest.recents.isEmpty else {
            pendingGuestImport = nil
            guestToImport = nil
            return
        }
        guestToImport = guest
        pendingGuestImport = GuestImport(favorites: guest.favorites.count, recents: guest.recents.count)
    }

    /// Adds the guest places to the signed-in account, as the guest list holds them now (an
    /// edit made on another device since the offer is imported as edited), then syncs.
    ///
    /// The guest copies stay until the account has really kept them: with a server, after a
    /// sync the server accepted (a recent the account's newer ten pushed out on the way, or one
    /// the pass never got to, stays a guest place); with none, once the local list holds them.
    /// Only entries exactly as imported are taken off: one edited meanwhile stays.
    func importGuestData() {
        defer { endGuestOffer() }
        guard let account = accountStore.account, guestToImport != nil else { return }
        let guest = guestSnapshot()
        let spots = favoritesStore.importFavorites(guest.favorites)
        recentsStore.importRecents(guest.recents)
        if backend.isConfigured {
            pendingGuestRemoval = (account.id, guest, listReads, spots)
            Task { await sync() }
        } else {
            finishGuestRemoval(of: guest, favorites: favoritesStore.favorites, recents: recentsStore.recents, spots: spots)
        }
    }

    /// After a pass the server accepted: the imported guest places it now holds come off the
    /// guest list. Only a pass that read the lists after the import (`read`, see
    /// `pendingGuestRemoval`) answers; an earlier one leaves it to the follow-up pass the import
    /// asked for.
    private func finishGuestRemoval(for account: Account, agreed: SyncSnapshot, read: Int) {
        guard let pending = pendingGuestRemoval, pending.accountID == account.id, read > pending.afterRead else { return }
        pendingGuestRemoval = nil
        finishGuestRemoval(of: pending.imported, favorites: agreed.favorites, recents: agreed.recents, spots: pending.spots)
    }

    /// Takes the imported places the account now holds off the guest list, then offers a choice
    /// for any guest favorite left because the account holds that place under another name, emoji
    /// or colour (`conflicting`). Without one, that copy would be offered again at every sign-in
    /// and importing it would change nothing. `spots`: the matches the import recorded, so each
    /// guest copy it skipped at one spot resolves to the account favorite it was skipped for.
    private func finishGuestRemoval(of imported: SyncSnapshot, favorites: [FavoritePlace], recents: [RecentSearch],
                                    spots: FavoritePlace.SpotMatches) {
        removeFromGuest(Self.kept(imported, favorites: favorites, recents: recents, spots: spots))
        let conflicts = Self.conflicting(imported.favorites, favorites: favorites, spots: spots)
        pendingGuestConflict = conflicts.isEmpty ? nil : GuestConflict(
            favorites: conflicts,
            accountNames: conflicts.map { Self.accountCopy(of: $0, in: favorites, spots: spots)?.displayTitle ?? $0.displayTitle },
            spots: spots.filter { match in conflicts.contains { $0.id == match.key } }
        )
    }

    // MARK: Guest favorites the account holds another way

    /// Guest favorites the account already holds as the same place (the strict rule) under
    /// another name, emoji or colour: "Mom's coffee" where the account says "Work coffee".
    /// `accountNames[i]` is the name the account shows its copy of `favorites[i]` under
    /// (`accountCopy`), so the prompt says which favorite each choice changes. `spots`: the
    /// account favorite the import matched each of them it skipped at one spot to, so "Use This
    /// Phone's Version" changes that one.
    struct GuestConflict: Equatable {
        let favorites: [FavoritePlace]
        let accountNames: [String]
        let spots: FavoritePlace.SpotMatches
    }

    private(set) var pendingGuestConflict: GuestConflict?

    /// The guest favorites `kept` leaves on the guest list only because the account's copy of
    /// that place has another name, emoji or colour of its own: the same place by the strict rule
    /// (`isSameNamedPlace`) whose details differ (`FavoritePlace.holdsDetails`), or an address the
    /// import skipped as renamed at one spot, the one account address it can be
    /// (`FavoritePlace.sameSpotMatch`), that the account shows under another name or with other
    /// details (`FavoritePlace.holdsAtSameSpot`). A place the account doesn't hold at all isn't
    /// one, nor is an ambiguous copy (the import added it as its own). Left out, either would stay
    /// on the guest list and be offered at every sign-in. `spots`: the matches the import
    /// recorded (`FavoritePlace.sameSpotMatch(in:recorded:)`).
    nonisolated static func conflicting(_ offered: [FavoritePlace], favorites: [FavoritePlace],
                                        spots: FavoritePlace.SpotMatches = [:]) -> [FavoritePlace] {
        let held = Set(kept(SyncSnapshot(favorites: offered, recents: [], updatedAt: Date()),
                            favorites: favorites, recents: [], spots: spots).favorites)
        return offered.filter { o in !held.contains(o) && accountCopy(of: o, in: favorites, spots: spots) != nil }
    }

    /// The account's copy of `guest` that a conflict choice concerns and "Use This Phone's
    /// Version" changes (`FavoritesStore.takingDetails`): the first of the same place by the strict
    /// rule, else the one address at its spot (`FavoritePlace.sameSpotMatch(in:recorded:)`, the
    /// one the import recorded when it recorded one); nil when neither.
    nonisolated static func accountCopy(of guest: FavoritePlace, in favorites: [FavoritePlace],
                                        spots: FavoritePlace.SpotMatches = [:]) -> FavoritePlace? {
        favorites.first { $0.isSameNamedPlace(as: guest) } ?? guest.sameSpotMatch(in: favorites, recorded: spots)
    }

    /// "Keep Account Version": the conflicting guest copies come off the guest list, so they
    /// aren't offered again. The account's copies don't change. A guest copy edited since (on
    /// another device) stays.
    func keepAccountVersion() {
        guard let conflict = pendingGuestConflict else { return }
        pendingGuestConflict = nil
        removeFromGuest(SyncSnapshot(favorites: conflict.favorites, recents: [], updatedAt: Date()))
    }

    /// "Use This Phone's Version": the account's copy of each place takes the guest copy's name,
    /// emoji and colour (`FavoritesStore.takeDetails`), and the guest copies come off the guest
    /// list as an import's do: once the server holds the change, or at once with no server.
    func useGuestVersion() {
        guard let conflict = pendingGuestConflict else { return }
        pendingGuestConflict = nil
        guard let account = accountStore.account else { return }
        favoritesStore.takeDetails(from: conflict.favorites, spots: conflict.spots)
        let imported = SyncSnapshot(favorites: conflict.favorites, recents: [], updatedAt: Date())
        if backend.isConfigured {
            pendingGuestRemoval = (account.id, imported, listReads, conflict.spots)
            Task { await sync() }
        } else {
            finishGuestRemoval(of: imported, favorites: favoritesStore.favorites, recents: recentsStore.recents,
                               spots: conflict.spots)
        }
    }

    /// "Not Now": both copies stay as they are, and the guest copy is offered again at the next
    /// sign-in.
    func declineGuestConflict() {
        pendingGuestConflict = nil
    }

    /// The part of `offered` an account's lists now hold: only these come off the guest list. A
    /// guest favorite counts when the account holds it exactly, with the same details, whatever its
    /// id (`FavoritePlace.isExactlyWithSameDetails`), or holds the same place by the strict rule
    /// (`isSameNamedPlace`) with every detail the guest copy has (`FavoritePlace.holdsDetails`): a
    /// copy 40 m away, or with an emoji the account's lacks, that the import skipped and whose
    /// missing details it gave the account's copy (`FavoritesStore.merging`). A guest copy whose
    /// own name, emoji or colour differs from the account's ("Mom's coffee" where the account says
    /// "Work coffee") stays, or that detail would be lost. A guest recent counts when the account
    /// holds it exactly (`RecentSearch.isExactly`), or holds its place: grouped with the account's
    /// recents by the recents merge's own rule (`PlaceIdentity.places`, as
    /// `RecentSearchesStore.newestPerPlace`), its group also holds one of the account's. A chain
    /// of visits reaching past 100 m is no group, so a guest visit at one end that was pushed past
    /// the newest ten stays though the account holds the visit 90 m away. Left on the guest list,
    /// a held copy would be offered again at every sign-in. A matching id alone isn't enough. An
    /// address the import skipped as renamed at one spot (whose details aren't given to another
    /// name) counts only once the one account address it can be (`FavoritePlace.sameSpotMatch`)
    /// shows it under the guest copy's name with its full address and all its details
    /// (`FavoritePlace.holdsAtSameSpot`, what "Use This Phone's Version" gives it). That address is
    /// the one the import recorded (`spots`, `FavoritePlace.sameSpotMatch(in:recorded:)`), not one
    /// resolved again against a list the import itself added to; until then it
    /// stays and is offered as a choice (`conflicting`). An ambiguous copy has no such match. A place the
    /// account dropped (deleted on another device meanwhile, or a recent pushed past the newest
    /// ten) stays a guest place.
    nonisolated static func kept(_ offered: SyncSnapshot, favorites: [FavoritePlace], recents: [RecentSearch],
                                 spots: FavoritePlace.SpotMatches = [:]) -> SyncSnapshot {
        SyncSnapshot(
            favorites: offered.favorites.filter { o in
                favorites.contains { $0.isExactlyWithSameDetails(o) || ($0.isSameNamedPlace(as: o) && $0.holdsDetails(of: o)) }
                    || o.sameSpotMatch(in: favorites, recorded: spots)?.holdsAtSameSpot(o) == true
            },
            recents: keptRecents(offered.recents, in: recents),
            updatedAt: Date()
        )
    }

    /// The guest recents `recents` holds (see `kept`): exactly, or in one strict group with one of
    /// them, grouped over both lists as the recents merge groups them.
    nonisolated private static func keptRecents(_ offered: [RecentSearch], in recents: [RecentSearch]) -> [RecentSearch] {
        let all = recents + offered
        var groupOf = [Int](repeating: 0, count: all.count)
        for (group, members) in PlaceIdentity.places(in: all, id: \.id, isSame: { $0.isSameNamedPlace(as: $1) }).enumerated() {
            for index in members { groupOf[index] = group }
        }
        return offered.enumerated().filter { offset, o in
            let group = groupOf[recents.count + offset]
            return recents.indices.contains { r in
                recents[r].isExactly(o) || (groupOf[r] == group && recents[r].isSameNamedPlace(as: o))
            }
        }.map(\.element)
    }

    /// Leaves the guest places where they are: on this device, signed out.
    func declineGuestImport() {
        endGuestOffer()
    }

    private func endGuestOffer() {
        pendingGuestImport = nil
        guestToImport = nil
    }

    // MARK: - Places from an earlier version

    /// The list older builds kept for whoever used the phone, quarantined at the upgrade
    /// (`UserDataVault.migrateIfNeeded`): its size, or nil when there is none or it isn't
    /// offered to whoever has the phone open now (only the guest, or the account signed in at
    /// the upgrade). Profile offers it; nothing is imported unless the person chooses to.
    var legacyPlaces: GuestImport? {
        _ = legacyRevision
        return UserDataVault.legacySnapshot(for: UserDataScope.scope(for: accountStore.account), flags: baseDefaults).map {
            GuestImport(favorites: $0.favorites.count, recents: $0.recents.count)
        }
    }

    /// Bumped when the quarantine changes, so Profile reads `legacyPlaces` again.
    private var legacyRevision = 0

    /// Deletes the quarantine once it has expired, then has Profile read `legacyPlaces` again.
    func refreshLegacyPlaces(now: Date = Date()) {
        UserDataVault.expireLegacy(flags: baseDefaults, now: now)
        legacyRevision &+= 1
    }

    /// Adds the quarantined list to whoever has the phone open (the guest places, or the account
    /// signed in at the upgrade), because they said these are theirs, and drops the quarantine.
    /// Recents past the newest ten don't fit and are dropped with it.
    func importLegacyPlaces() {
        let scope = UserDataScope.scope(for: accountStore.account)
        guard !isChangingAccount, favoritesStore.scope == scope, recentsStore.scope == scope,
              let legacy = UserDataVault.legacySnapshot(for: scope, flags: baseDefaults) else { return }
        // The quarantine is deleted below, so nothing may be skipped as a nearby renamed copy:
        // only the same place under the same name.
        favoritesStore.importFavorites(legacy.favorites, skippingNearby: false)
        recentsStore.importRecents(legacy.recents)
        UserDataVault.discardLegacy(flags: baseDefaults)
        refreshLegacyPlaces()
    }

    /// Deletes the quarantined list from this phone.
    func discardLegacyPlaces() {
        UserDataVault.discardLegacy(flags: baseDefaults)
        refreshLegacyPlaces()
    }

    // MARK: - Sign-out

    enum SignOutOutcome: Equatable {
        case signedOut
        /// Not signed out: the account has places the server doesn't have (offline, sync paused
        /// from Tower, or a build with no server), and signing out would delete them. Ask, then
        /// call `signOut(discardingUnsynced: true)`.
        case wouldDiscardUnsynced
        /// Not signed out: another sign-in, sign-out or deletion is still finishing.
        case busy
    }

    /// Signs out and removes this account's places from this device: its favorites and
    /// recents, its sync base, the resumable trip and the widget's trip and Drive Home. The
    /// server keeps them; signing in again brings them back. The guest places (if any) show again.
    ///
    /// One last sync first (after any pass already running), so an edit still waiting on the push
    /// debounce reaches the server. If that can't happen and the device holds places the server
    /// never got, nothing is cleared unless `discardingUnsynced`.
    func signOut(discardingUnsynced: Bool = false) async -> SignOutOutcome {
        await launchReconciled()
        guard beginAccountChange() else { return .busy }
        defer { isChangingAccount = false }
        pushTask?.cancel()
        // What the person agreed to lose by confirming: the places as they were then. Anything
        // that changes after it is held, not erased.
        var consented = discardingUnsynced ? accountStore.account.flatMap(localCopy(of:)) : nil
        if let account = accountStore.account {
            var synced = await syncNow()
            // An edit made while that pass was talking to the server is still only here: one
            // more pass for it.
            if synced, accountStore.account?.id == account.id, hasUnsyncedChanges(for: account) {
                synced = await syncNow()
            }
            guard accountStore.account?.id == account.id else { return .signedOut }
            // Checked whatever the passes said: only what matches the last agreed copy is safe
            // to remove from this phone.
            if !discardingUnsynced, hasUnsyncedChanges(for: account) { return .wouldDiscardUnsynced }
            // Nothing unsynced (or the person chose to discard it): this is what may go.
            if !discardingUnsynced { consented = localCopy(of: account) }
        }
        // The session goes before the change is announced: the SDK drops it on this device
        // before its network call, so a Tower fetch or proxy call the announcement sets off goes
        // signed out, never as the outgoing account.
        GoogleAccountSignIn.signOut()
        let leaving = accountStore.account
        try? await backend.signOut()
        // Checked again under the account-change lock, after the last await: an edit made
        // after the check (or after the person agreed to discard) never reached the server and
        // can't now, so the account's copy is held on this device for its next sign-in instead
        // of deleted.
        let changed = leaving.map { account in
            guard let consented, let now = localCopy(of: account) else { return false }
            return !now.hasSameContent(as: consented)
        } ?? false
        clearDeviceCopy(of: leaving, keepingPlaces: changed)
        status = .idle
        await purgePlaceCaches()
        return .signedOut
    }

    /// Whether this device holds anything for `account` that differs from what it last agreed on
    /// with the server. With no server, any place at all.
    func hasUnsyncedChanges(for account: Account) -> Bool {
        guard let local = localCopy(of: account) else { return false }
        return !local.hasSameContent(as: base(for: account))
    }

    /// The account's places on this device, while the stores hold its copy.
    private func localCopy(of account: Account) -> SyncSnapshot? {
        let scope = UserDataScope.account(account.id)
        guard favoritesStore.scope == scope, recentsStore.scope == scope else { return nil }
        return SyncSnapshot(favorites: favoritesStore.favorites, recents: recentsStore.recents, updatedAt: Date())
    }

    /// App Review requires that an account created in the app can be deleted in the app. Server
    /// first, so a failure leaves the account signed in with the error shown; then everything
    /// the account left on this device, and the provider session.
    ///
    /// Bound to the account open when it starts: the server deletes only that account (the
    /// backend checks its session is still it), and its places leave this device whatever
    /// happened meanwhile, but the sign-out and the switch to the guest list only happen while
    /// it is still the account open. No other sign-in or sign-out can start until it's done.
    func deleteAccount() async throws {
        await launchReconciled()
        guard let account = accountStore.account else { return }
        guard beginAccountChange() else { throw SyncError.busy }
        defer { isChangingAccount = false }
        pushTask?.cancel()
        if backend.isConfigured {
            // An account with Sign in with Apple linked (however it signed in here) confirms
            // with Apple once more, so the server can revoke Kova's Apple tokens too: the same
            // test `delete-account` makes. Backing out of that prompt cancels the deletion, with
            // no error shown.
            var appleCode: String?
            let linkedToApple: Bool
            if account.provider == .apple {
                linkedToApple = true
            } else {
                do {
                    linkedToApple = try await backend.hasLinkedAppleIdentity(userID: account.id)
                } catch {
                    if accountStore.account?.id == account.id { status = .error(error.localizedDescription) }
                    throw error
                }
            }
            if linkedToApple {
                do {
                    appleCode = try await appleAuthorizationCode()
                } catch {
                    if !Self.isCancellation(error), accountStore.account?.id == account.id {
                        status = .error(error.localizedDescription)
                    }
                    throw error
                }
            }
            do {
                status = .syncing
                try await backend.deleteAccount(userID: account.id, appleAuthorizationCode: appleCode)
            } catch {
                if accountStore.account?.id == account.id { status = .error(error.localizedDescription) }
                throw error
            }
        }
        // The old shared list it was offered at the upgrade goes with it.
        UserDataVault.discardLegacy(ownedBy: account.id, flags: baseDefaults)
        refreshLegacyPlaces()
        guard accountStore.account?.id == account.id else {
            // Someone else's account is open now: only the deleted one's copy goes.
            clearAccountData(account.id)
            return
        }
        clearDeviceCopy(of: account)
        GoogleAccountSignIn.signOut()
        status = .idle
        await purgePlaceCaches()
    }

    /// The person backed out of Apple's confirmation.
    static func isCancellation(_ error: any Error) -> Bool {
        (error as? ASAuthorizationError)?.code == .canceled || error is CancellationError
    }

    /// `keepingPlaces`: the account's favorites, recents and sync base stay on this device
    /// (under its own keys, read only by that account) for places that never reached the server;
    /// its next sign-in merges them up. Everything else still goes, the parked car included.
    func clearDeviceCopy(of account: Account?, keepingPlaces: Bool = false) {
        pushTask?.cancel()
        // Any sync pass still awaiting the server finds the generation moved on and writes
        // nothing back: no stale base, no places applied to a list that's been cleared.
        generation &+= 1
        pendingGuestImport = nil
        guestToImport = nil
        pendingGuestRemoval = nil
        pendingGuestConflict = nil
        // The widget first: switching to the guest list below republishes the guest's own Home.
        clearWidget()
        accountStore.signOut()
        if let account {
            if keepingPlaces {
                baseDefaults.removeObject(forKey: UserDataScope.account(account.id).key(PlaceCollections.key))
                UserDataVault.markHeld(account.id, flags: baseDefaults)
                clearParkedCar(account.id)
                clearFeedback(account.id)
            } else {
                clearAccountData(account.id)
            }
        }
    }

    /// Bumped whenever the device copy is cleared; a sync pass only writes while it's unchanged.
    private var generation = 0

    private func schedulePush() {
        guard isSignedIn, backend.isConfigured, RemoteFlags.allows(.sync) else { return }
        pushTask?.cancel()
        pushTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.pushDebounce)
            guard !Task.isCancelled else { return }
            await self.sync()
        }
    }

    /// Waits out any pass already running (up to ~15 s), then runs one, and says whether this
    /// device and the server ended up agreeing.
    private func syncNow() async -> Bool {
        guard backend.isConfigured, RemoteFlags.allows(.sync) else { return false }
        for _ in 0..<300 where isSyncing {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard !isSyncing else { return false }
        return await sync()
    }

    /// One pull → merge → apply → push pass. Passes never overlap: a request that arrives while one
    /// is running is folded into a single follow-up pass, so two pushes can't race each other.
    /// True when the pass (and any follow-up) completed.
    @discardableResult
    func sync() async -> Bool {
        guard let account = accountStore.account, backend.isConfigured else { return false }
        guard !isSyncing else {
            needsAnotherPass = true
            return false
        }
        isSyncing = true
        defer { isSyncing = false }
        // Checked even while Tower has sync switched off: an ended session still signs out.
        if await sessionHasEnded(for: account) { return false }
        guard RemoteFlags.allows(.sync) else { return false }
        let startedIn = generation
        /// Still the same account, and nothing cleared since this pass began.
        func stillCurrent() -> Bool { generation == startedIn && accountStore.account?.id == account.id }

        var conflicts = 0
        repeat {
            needsAnotherPass = false
            status = .syncing
            do {
                let remote = try await backend.pull(for: account)
                // The account can change while awaiting; never merge one user's data into another's.
                guard stillCurrent() else { return false }
                // Only ever the account's own copy: never the guest places, never another account's.
                let scope = UserDataScope.account(account.id)
                guard favoritesStore.scope == scope, recentsStore.scope == scope else { return false }
                listReads += 1
                let read = listReads
                let local = SyncSnapshot(
                    favorites: favoritesStore.favorites,
                    recents: recentsStore.recents,
                    updatedAt: Date()
                )
                var merged = SyncSnapshot.merged(local: local, remote: remote, base: base(for: account))
                // Replaces only the row just pulled (see `SyncBackend.push`).
                merged.revision = remote.revision
                if !merged.hasSameContent(as: remote) {
                    // Strictly after the revision it replaces, so a write always moves the
                    // revision on and another device's conditional write against the old one
                    // fails (the clock alone could repeat it, or run behind the server's).
                    merged.updatedAt = Self.writeTime(after: remote.updatedAt)
                    let receipt = try await backend.push(merged, for: account)
                    // Signed out (or cleared) while the push was in flight: the base is gone on
                    // purpose. Writing it back would make the next sign-in read the server's
                    // places as deleted on this device.
                    guard stillCurrent() else { return false }
                    // The base records the write as the server committed it: its time (a clamp
                    // may have moved it back from the one sent) and its revision.
                    merged.updatedAt = receipt.updatedAt
                    merged.revision = receipt.revision
                } else {
                    // Nothing to write: the server's copy is the agreed one, at its own time.
                    merged.updatedAt = remote.updatedAt
                }
                // Only now, with the server holding `merged`, does this device take it on: a
                // push that lost the race leaves nothing applied, so the retry merges the
                // other device's copy against the same base (a place it deleted meanwhile isn't
                // read back as an addition made here).
                guard favoritesStore.scope == scope, recentsStore.scope == scope else { return false }
                let current = SyncSnapshot(favorites: favoritesStore.favorites, recents: recentsStore.recents, updatedAt: Date())
                var applied = merged
                if !current.hasSameContent(as: local) {
                    // Edited here while the push was out: those edits stay, on top of what the
                    // server took, and go up in one more pass.
                    applied = SyncSnapshot.merged(local: current, remote: merged, base: local)
                    needsAnotherPass = true
                }
                if !applied.hasSameContent(as: current) {
                    favoritesStore.applySynced(applied.favorites)
                    recentsStore.applySynced(applied.recents)
                }
                saveBase(merged, for: account)
                // Places held after a sign-out are on the server now.
                UserDataVault.releaseHeld(account.id, flags: baseDefaults)
                finishGuestRemoval(for: account, agreed: merged, read: read)
                status = .idle
            } catch SyncError.conflict where conflicts < 3 {
                // Another device pushed between this pass's pull and push: pull its copy and
                // merge again rather than overwrite it.
                conflicts += 1
                guard stillCurrent() else { return false }
                needsAnotherPass = true
            } catch {
                if stillCurrent() { status = .error(error.localizedDescription) }
                return false
            }
        } while needsAnotherPass
        return true
    }

    /// A write time strictly after `revision` (and not before now).
    nonisolated static func writeTime(after revision: Date, now: Date = Date()) -> Date {
        max(now, revision.addingTimeInterval(0.001))
    }

    // MARK: - Merge base

    private func baseKey(for account: Account) -> String {
        UserDataVault.syncBaseKey(for: account.id)
    }

    /// What this device last agreed on with the server. Empty on a device's first sync, which
    /// makes the first merge a plain union — nothing on either side is mistaken for a deletion.
    private func base(for account: Account) -> SyncSnapshot {
        guard let data = baseDefaults.data(forKey: baseKey(for: account)),
              let snapshot = try? JSONDecoder().decode(SyncSnapshot.self, from: data) else { return .empty }
        return snapshot
    }

    private func saveBase(_ snapshot: SyncSnapshot, for account: Account) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        baseDefaults.set(data, forKey: baseKey(for: account))
    }
}
