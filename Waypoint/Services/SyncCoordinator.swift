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

    init(
        favoritesStore: FavoritesStore,
        recentsStore: RecentSearchesStore,
        accountStore: AccountStore = .shared,
        backend: SupabaseBackend = .shared,
        baseDefaults: UserDefaults = .standard
    ) {
        self.favoritesStore = favoritesStore
        self.recentsStore = recentsStore
        self.accountStore = accountStore
        self.backend = backend
        self.baseDefaults = baseDefaults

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

    func signIn(with authorization: ASAuthorization) async {
        guard
            let localAccount = AppleSignIn.account(from: authorization),
            let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
            let tokenData = credential.identityToken,
            let idToken = String(data: tokenData, encoding: .utf8)
        else {
            status = .error("Apple didn't return a usable credential.")
            return
        }
        await finishSignIn(localAccount: localAccount) {
            try await self.backend.signInWithApple(idToken: idToken)
        }
    }

    func signInWithGoogle(presenting viewController: UIViewController) async {
        do {
            let (idToken, localAccount) = try await GoogleAccountSignIn.signIn(presenting: viewController)
            await finishSignIn(localAccount: localAccount) {
                try await self.backend.signInWithGoogle(idToken: idToken)
            }
        } catch {
            status = .error(error.localizedDescription)
        }
    }

    /// Shared tail end of both sign-in flows: exchange the provider's token for a Supabase
    /// session if a backend is configured, falling back to a local-only identity either way — no
    /// server yet, or the server rejected/was unreachable — so sign-in never hard-fails just
    /// because sync can't happen.
    private func finishSignIn(localAccount: Account, remote: () async throws -> Account) async {
        guard backend.isConfigured else {
            accountStore.signIn(localAccount)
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
            await sync()
        } catch {
            accountStore.signIn(localAccount)
            status = .error(error.localizedDescription)
        }
    }

    func signOut() {
        pushTask?.cancel()
        if let account = accountStore.account {
            baseDefaults.removeObject(forKey: baseKey(for: account))
        }
        accountStore.signOut()
        status = .idle
        GoogleAccountSignIn.signOut()
        Task { try? await backend.signOut() }
    }

    /// Deletes the account on the server, then signs out. Throws — and leaves the user signed
    /// in — if the server couldn't do it, so nobody is told their account is gone when it isn't.
    ///
    /// Favorites and recents on this device stay: they were the user's before the account
    /// existed, and they still sync between their own devices through iCloud, not this server.
    func deleteAccount() async throws {
        pushTask?.cancel()
        if backend.isConfigured {
            // Apple accounts confirm with Apple once more, so the deletion can revoke Waypoint's
            // access there too. Cancelling that prompt cancels the deletion.
            let appleCode = accountStore.account?.provider == .apple
                ? try await AppleSignIn.freshAuthorizationCode()
                : nil
            try await backend.deleteAccount(appleAuthorizationCode: appleCode)
        }
        signOut()
    }

    private func schedulePush() {
        guard isSignedIn, backend.isConfigured else { return }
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
        guard let account = accountStore.account, backend.isConfigured else { return }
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
        "com.danielguzman.waypoint.syncBase.\(account.id)"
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
