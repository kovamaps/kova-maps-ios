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
    private var isSyncing = false
    private var needsAnotherPass = false
    /// Per-device, so plain `UserDefaults` — the base must not ride iCloud to the user's other
    /// devices, or every device would share one idea of "what I last saw".
    private let baseDefaults: UserDefaults
    private var foregroundObserver: NSObjectProtocol?

    /// Device storage the account flows touch, injectable for tests.
    private let guestSnapshot: () -> SyncSnapshot
    private let removeFromGuest: (SyncSnapshot) -> Void
    private let clearAccountData: (String) -> Void
    private let clearWidget: () -> Void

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
        }
    ) {
        self.favoritesStore = favoritesStore
        self.recentsStore = recentsStore
        self.accountStore = accountStore
        self.backend = backend
        self.baseDefaults = baseDefaults
        self.guestSnapshot = { UserDataVault.guestSnapshot(location: location) }
        self.removeFromGuest = { UserDataVault.removeFromGuest($0, location: location) }
        self.clearAccountData = { UserDataVault.clearAccount($0, location: location, flags: baseDefaults) }
        self.clearWidget = clearWidget

        favoritesStore.onChange = { [weak self] in self?.schedulePush() }
        recentsStore.onChange = { [weak self] in self?.schedulePush() }

        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.sync() }
            }
        }

        refreshLegacyPlaces()
        if accountStore.isSignedIn {
            Task { await sync() }
        }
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
    /// holds them (see `importGuestData`).
    private var pendingGuestRemoval: (accountID: String, imported: SyncSnapshot)?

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
        favoritesStore.importFavorites(guest.favorites)
        recentsStore.importRecents(guest.recents)
        if backend.isConfigured {
            pendingGuestRemoval = (account.id, guest)
            Task { await sync() }
        } else {
            removeFromGuest(Self.kept(guest, favorites: favoritesStore.favorites, recents: recentsStore.recents))
        }
    }

    /// After a pass the server accepted: the imported guest places it now holds come off the
    /// guest list.
    private func finishGuestRemoval(for account: Account, agreed: SyncSnapshot) {
        guard let pending = pendingGuestRemoval, pending.accountID == account.id else { return }
        pendingGuestRemoval = nil
        removeFromGuest(Self.kept(pending.imported, favorites: agreed.favorites, recents: agreed.recents))
    }

    /// The part of `offered` an account's lists now hold.
    nonisolated static func kept(_ offered: SyncSnapshot, favorites: [FavoritePlace], recents: [RecentSearch]) -> SyncSnapshot {
        func place(_ title: String, _ subtitle: String) -> String { "\(title)\u{1}\(subtitle)" }
        let favoriteIDs = Set(favorites.map(\.id)), favoritePlaces = Set(favorites.map { place($0.title, $0.subtitle) })
        let recentIDs = Set(recents.map(\.id)), recentPlaces = Set(recents.map { place($0.title, $0.subtitle) })
        return SyncSnapshot(
            favorites: offered.favorites.filter { favoriteIDs.contains($0.id) || favoritePlaces.contains(place($0.title, $0.subtitle)) },
            recents: offered.recents.filter { recentIDs.contains($0.id) || recentPlaces.contains(place($0.title, $0.subtitle)) },
            updatedAt: Date()
        )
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
    /// (`UserDataVault.migrateIfNeeded`): its size, or nil when there is none. Profile offers it;
    /// nothing is imported unless the person chooses to.
    private(set) var legacyPlaces: GuestImport?

    func refreshLegacyPlaces() {
        legacyPlaces = UserDataVault.legacySnapshot(flags: baseDefaults).map {
            GuestImport(favorites: $0.favorites.count, recents: $0.recents.count)
        }
    }

    /// Adds the quarantined list to whoever has the phone open (the account, or the guest
    /// places), because they said these are theirs, and drops the quarantine. Recents past the
    /// newest ten don't fit and are dropped with it.
    func importLegacyPlaces() {
        guard !isChangingAccount, let legacy = UserDataVault.legacySnapshot(flags: baseDefaults) else { return }
        favoritesStore.importFavorites(legacy.favorites)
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
        guard beginAccountChange() else { return .busy }
        defer { isChangingAccount = false }
        pushTask?.cancel()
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
        }
        clearDeviceCopy(of: accountStore.account)
        status = .idle
        GoogleAccountSignIn.signOut()
        try? await backend.signOut()
        return .signedOut
    }

    /// Whether this device holds anything for `account` that differs from what it last agreed on
    /// with the server. With no server, any place at all.
    func hasUnsyncedChanges(for account: Account) -> Bool {
        let scope = UserDataScope.account(account.id)
        guard favoritesStore.scope == scope, recentsStore.scope == scope else { return false }
        let local = SyncSnapshot(favorites: favoritesStore.favorites, recents: recentsStore.recents, updatedAt: Date())
        return !local.hasSameContent(as: base(for: account))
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
        guard let account = accountStore.account else { return }
        guard beginAccountChange() else { throw SyncError.busy }
        defer { isChangingAccount = false }
        pushTask?.cancel()
        if backend.isConfigured {
            status = .syncing
            do {
                try await backend.deleteAccount(userID: account.id)
            } catch {
                if accountStore.account?.id == account.id { status = .error(error.localizedDescription) }
                throw error
            }
        }
        guard accountStore.account?.id == account.id else {
            // Someone else's account is open now: only the deleted one's copy goes.
            clearAccountData(account.id)
            return
        }
        clearDeviceCopy(of: account)
        GoogleAccountSignIn.signOut()
        status = .idle
    }

    func clearDeviceCopy(of account: Account?) {
        pushTask?.cancel()
        // Any sync pass still awaiting the server finds the generation moved on and writes
        // nothing back: no stale base, no places applied to a list that's been cleared.
        generation &+= 1
        pendingGuestImport = nil
        guestToImport = nil
        pendingGuestRemoval = nil
        // The widget first: switching to the guest list below republishes the guest's own Home.
        clearWidget()
        accountStore.signOut()
        if let account { clearAccountData(account.id) }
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
        guard let account = accountStore.account, backend.isConfigured, RemoteFlags.allows(.sync) else { return false }
        guard !isSyncing else {
            needsAnotherPass = true
            return false
        }
        isSyncing = true
        defer { isSyncing = false }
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
                    try await backend.push(merged, for: account)
                    // Signed out (or cleared) while the push was in flight: the base is gone on
                    // purpose. Writing it back would make the next sign-in read the server's
                    // places as deleted on this device.
                    guard stillCurrent() else { return false }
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
                finishGuestRemoval(for: account, agreed: merged)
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
