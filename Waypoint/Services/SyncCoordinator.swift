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
    private let backend: SupabaseBackend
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
    private let clearGuest: () -> Void
    private let clearAccountData: (String) -> Void
    private let clearWidget: () -> Void

    init(
        favoritesStore: FavoritesStore,
        recentsStore: RecentSearchesStore,
        accountStore: AccountStore = .shared,
        backend: SupabaseBackend = .shared,
        baseDefaults: UserDefaults = .standard,
        location: UserDataLocation = .live,
        clearWidget: @escaping () -> Void = { NavigationWidgetDataStore.clearAll() }
    ) {
        self.favoritesStore = favoritesStore
        self.recentsStore = recentsStore
        self.accountStore = accountStore
        self.backend = backend
        self.baseDefaults = baseDefaults
        self.guestSnapshot = { UserDataVault.guestSnapshot(location: location) }
        self.clearGuest = { UserDataVault.clearGuest(location: location) }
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

        if accountStore.isSignedIn {
            Task { await sync() }
        }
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
        let guest = guestSnapshot()
        guard backend.isConfigured else {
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

    func offerGuestImport(_ guest: SyncSnapshot) {
        guard !guest.favorites.isEmpty || !guest.recents.isEmpty else {
            pendingGuestImport = nil
            guestToImport = nil
            return
        }
        guestToImport = guest
        pendingGuestImport = GuestImport(favorites: guest.favorites.count, recents: guest.recents.count)
    }

    /// Adds the guest places to the signed-in account (then syncs them), and empties the guest
    /// list so they aren't offered again.
    func importGuestData() {
        defer { pendingGuestImport = nil; guestToImport = nil }
        guard accountStore.isSignedIn, let guest = guestToImport else { return }
        favoritesStore.importFavorites(guest.favorites)
        recentsStore.importRecents(guest.recents)
        clearGuest()
    }

    /// Leaves the guest places where they are: on this device, signed out.
    func declineGuestImport() {
        pendingGuestImport = nil
        guestToImport = nil
    }

    // MARK: - Sign-out

    /// Signs out and removes this account's places from this device: its favorites and
    /// recents, its sync base, and the widget's trip and Drive Home. The server keeps them;
    /// signing in again brings them back. The guest places (if any) show again.
    ///
    /// One last sync first, so an edit made in the last couple of seconds (still waiting on the
    /// push debounce) reaches the server before the device copy goes.
    func signOut() async {
        pushTask?.cancel()
        if backend.isConfigured { await sync() }
        let account = accountStore.account
        clearDeviceCopy(of: account)
        status = .idle
        GoogleAccountSignIn.signOut()
        try? await backend.signOut()
    }

    /// App Review requires that an account created in the app can be deleted in the app. Server
    /// first, so a failure leaves the account signed in with the error shown; then everything
    /// the account left on this device, and the provider session.
    func deleteAccount() async throws {
        pushTask?.cancel()
        if backend.isConfigured {
            status = .syncing
            do {
                try await backend.deleteAccount()
            } catch {
                status = .error(error.localizedDescription)
                throw error
            }
        }
        clearDeviceCopy(of: accountStore.account)
        GoogleAccountSignIn.signOut()
        status = .idle
    }

    func clearDeviceCopy(of account: Account?) {
        pendingGuestImport = nil
        guestToImport = nil
        // The widget first: switching to the guest list below republishes the guest's own Home.
        clearWidget()
        accountStore.signOut()
        if let account { clearAccountData(account.id) }
    }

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

    /// One pull → merge → apply → push pass. Passes never overlap: a request that arrives while one
    /// is running is folded into a single follow-up pass, so two pushes can't race each other.
    private func sync() async {
        guard let account = accountStore.account, backend.isConfigured, RemoteFlags.allows(.sync) else { return }
        guard !isSyncing else {
            needsAnotherPass = true
            return
        }
        isSyncing = true
        defer { isSyncing = false }

        repeat {
            needsAnotherPass = false
            status = .syncing
            do {
                let remote = try await backend.pull(for: account)
                // The account can change while awaiting; never merge one user's data into another's.
                guard accountStore.account?.id == account.id else { return }
                // Only ever the account's own copy: never the guest places, never another account's.
                let scope = UserDataScope.account(account.id)
                guard favoritesStore.scope == scope, recentsStore.scope == scope else { return }
                let local = SyncSnapshot(
                    favorites: favoritesStore.favorites,
                    recents: recentsStore.recents,
                    updatedAt: Date()
                )
                let merged = SyncSnapshot.merged(local: local, remote: remote, base: base(for: account))
                if !merged.hasSameContent(as: local) {
                    favoritesStore.applySynced(merged.favorites)
                    recentsStore.applySynced(merged.recents)
                }
                if !merged.hasSameContent(as: remote) {
                    try await backend.push(merged, for: account)
                }
                saveBase(merged, for: account)
                status = .idle
            } catch {
                status = .error(error.localizedDescription)
                return
            }
        } while needsAnotherPass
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
