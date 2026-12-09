import Foundation

/// Everything Waypoint would need from a server, and nothing more.
///
/// This exists now so tomorrow's backend choice is a swap rather than a rewrite. The app has never
/// had a server — favorites and recents live on the device and already ride iCloud's key-value
/// store between the user's *Apple* devices. The only thing an account actually buys is reaching
/// a phone that isn't Apple's, which is the whole reason for wanting one.
///
/// Nothing here is implemented against a real service yet. `UnconfiguredBackend` is the shipped
/// default and it fails loudly instead of pretending to sync, so no screen can ever show a
/// "Synced" state that didn't happen.
protocol SyncBackend: Sendable {
    /// Whatever the server currently holds for this account, with its revision (`updated_at` and `version`).
    func pull(for account: Account) async throws -> SyncSnapshot
    /// Replaces the server's copy with this one, but only if the server still holds
    /// `snapshot.revision` (nil: no copy at all). Otherwise throws `SyncError.conflict`: another
    /// device wrote in between, and its write must be merged rather than overwritten. Returns
    /// what the server stamped on the write it committed.
    func push(_ snapshot: SyncSnapshot, for account: Account) async throws -> SyncPushReceipt
}

/// What a push left on the server: the row's `updated_at` as the database stamped it (a server
/// clamp, such as Tower 0027's `sync_snapshots_touch`, may have moved it back from the time
/// sent) and the row's new revision. The merge base records these, not the time sent.
struct SyncPushReceipt: Equatable, Sendable {
    let updatedAt: Date
    let revision: String
}

/// What `SyncCoordinator` needs of the account server: sync plus the sign-in, sign-out and
/// deletion calls (`SupabaseBackend`; a stub in tests).
protocol AccountBackend: SyncBackend {
    var isConfigured: Bool { get }
    func signInWithApple(idToken: String, nonce: String) async throws -> Account
    func signInWithGoogle(idToken: String, accessToken: String, nonce: String) async throws -> Account
    /// Ends the session, on this device first (before any network call), then on the server.
    func signOut() async throws
    /// Deletes the account `userID`, and only that one: refused (`SyncError.accountChanged`)
    /// when the session the backend holds belongs to anyone else. `appleAuthorizationCode`, a
    /// fresh one for Sign in with Apple accounts, lets the server revoke Kova's Apple tokens.
    func deleteAccount(userID: String, appleAuthorizationCode: String?) async throws
    /// Whether Sign in with Apple is linked to `userID`, whichever way it signed in on this
    /// device: the server's `delete-account` asks for an Apple confirmation whenever it is.
    /// Throws when that couldn't be read (offline, or the session isn't `userID`'s).
    func hasLinkedAppleIdentity(userID: String) async throws -> Bool
    /// Whether `account` still has a session (see `AccountSessionState`).
    func sessionState(for account: Account) async -> AccountSessionState
    /// Drops, on this device only, a stored session that isn't `accountID`'s (nil: any). False
    /// when that couldn't be settled (the keychain couldn't be read, or a session changed while
    /// it was being checked): try again later, never read it as "no session".
    @discardableResult
    func endSessionNotOwned(by accountID: String?) async -> Bool
}

/// What the backend knows of an account's session.
enum AccountSessionState: Equatable, Sendable {
    /// The account's own session is there (refreshed if it had to be).
    case current
    /// Gone: revoked, the account deleted elsewhere, a refresh refused, or replaced by another
    /// account's. Signing in again is the only way back.
    case ended
    /// Couldn't tell (offline while refreshing): try again later.
    case unknown
}

/// The user data worth carrying between devices. Deliberately just the two local stores — nothing
/// else in the app is user-authored, and route history isn't something to upload by default.
struct SyncSnapshot: Codable, Equatable {
    var favorites: [FavoritePlace]
    var recents: [RecentSearch]
    /// When this snapshot was produced. Informational only — conflicts are resolved by
    /// `merged(local:remote:base:)`, not by comparing timestamps.
    var updatedAt: Date
    /// The server's version of the row this came from (pulled), or that a push expects to
    /// replace. Also stored in the merge base. Excluded from snapshot equality.
    var revision: String? = nil

    enum CodingKeys: String, CodingKey { case favorites, recents, updatedAt, revision }

    static func == (a: SyncSnapshot, b: SyncSnapshot) -> Bool {
        a.favorites == b.favorites && a.recents == b.recents && a.updatedAt == b.updatedAt
    }

    static let empty = SyncSnapshot(favorites: [], recents: [], updatedAt: .distantPast)

    /// Same favorites and recents, ignoring when the snapshot was stamped.
    func hasSameContent(as other: SyncSnapshot) -> Bool {
        favorites == other.favorites && recents == other.recents
    }

    /// Three-way merge of this device's data with the server's, against `base` — the snapshot
    /// this device last agreed on with the server.
    ///
    /// Without a base, two devices pushing whole snapshots just overwrite each other: a favorite
    /// added on one phone vanishes the next time the other phone pushes. The base is what tells an
    /// item *added* on one side apart from an item *deleted* on the other — both look like "only
    /// one side has it", but only a deleted item was in the base. That keeps the server's single
    /// row per user as it is; no per-item rows or server-side tombstones needed.
    ///
    /// Conflicts resolve toward keeping data: an item edited on one side and deleted on the other
    /// survives with the edit, and an item edited on both sides keeps this device's version.
    static func merged(local: SyncSnapshot, remote: SyncSnapshot, base: SyncSnapshot) -> SyncSnapshot {
        // One per id, or per place by the strict rule (`PlaceIdentity.isSameNamedPlace`) over
        // the whole list (`PlaceIdentity.places`): a drop here spreads to every device, so two
        // names are never one place (a dentist and a bank in one building), two "Walmart,
        // Orlando" 5 km apart stay two, a copy with no subtitle never joins two branches that
        // each have one, and a chain of copies reaching past 100 m stays apart in any order.
        // One Home and one Work: each device can set the role on a different favorite.
        let favorites = oneFavoritePerRole(collapsingFavorites(
            mergeItems(local: local.favorites, remote: remote.favorites, base: base.favorites)
                .map { keepingAddress(of: $0, from: local.favorites, base: base.favorites) }))
        // Recents are a most-recent-first list of the last ten, so after merging they're
        // re-deduplicated by place (keeping the newest visit) and re-trimmed.
        let recents = RecentSearchesStore.newestPerPlace(
            mergeItems(local: local.recents, remote: remote.recents, base: base.recents))
        return SyncSnapshot(favorites: favorites, recents: recents, updatedAt: Date())
    }

    /// One favorite per id or per place by the strict rule (`FavoritePlace.isSameNamedPlace`),
    /// grouped over the whole list (`PlaceIdentity.places`): copies collapse only when every one
    /// of them matches every other, so no order of `items` folds two branches into a copy between
    /// them, or drops one end of a chain of copies reaching past 100 m (three "Starbucks, 1 Airport
    /// Blvd" 90 m apart in a row all stay). Of each place the earliest copy is kept. A Home or
    /// Work on a collapsed copy moves to the kept one when it has none and no kept favorite holds
    /// that role; two copies holding different roles both stay, so no role is lost. Favorites
    /// carry no edit time, so the kept copy's name, emoji and colour win, but one it lacks is taken
    /// from a collapsed copy (`FavoritePlace.fillingDetails`): a rename or emoji made on one
    /// device isn't lost to the other device's plain copy.
    static func collapsingFavorites(_ items: [FavoritePlace]) -> [FavoritePlace] {
        // Each kept copy with its position in `items` and a role a collapsed copy held, waiting
        // for it: given once every copy is placed, so a role another favorite holds isn't doubled.
        var kept: [(index: Int, place: FavoritePlace, pending: FavoritePlace.Role?)] = []
        for group in PlaceIdentity.places(in: items, id: \.id, isSame: { $0.isSameNamedPlace(as: $1) }) {
            // Every copy in the group is the one place: only two different roles keep two.
            var copies: [(index: Int, place: FavoritePlace, pending: FavoritePlace.Role?)] = []
            for index in group {
                let item = items[index]
                guard let k = copies.indices.first(where: { k in
                    let role = copies[k].place.role ?? copies[k].pending
                    return role == nil || item.role == nil || role == item.role
                }) else {
                    copies.append((index, item, nil))
                    continue
                }
                if copies[k].place.role == nil, let role = item.role { copies[k].pending = role }
                copies[k].place = copies[k].place.fillingDetails(from: item)
            }
            kept += copies
        }
        kept.sort { $0.index < $1.index }
        var result = kept.map(\.place)
        for (k, copy) in kept.enumerated() {
            guard let role = copy.pending, !result.contains(where: { $0.role == role }) else { continue }
            result[k].role = role
        }
        return result
    }

    /// At most one favorite per role. Two devices can each make a different favorite Home (one
    /// sets it here while the other, offline, sets it on another place), and the merge keeps both
    /// edits: the earliest in list order keeps the role and the others lose it. Every favorite
    /// stays; only the extra roles are cleared.
    static func oneFavoritePerRole(_ items: [FavoritePlace]) -> [FavoritePlace] {
        var held = Set<FavoritePlace.Role>()
        var result = items
        for index in result.indices {
            guard let role = result[index].role else { continue }
            if !held.insert(role).inserted { result[index].role = nil }
        }
        return result
    }

    /// An older build's copy of a saved address comes back without the address fields it can't
    /// read: this device's are kept, or the address would reopen through a billed place lookup.
    /// A device that no longer has the item (deleted here, or never synced to it) takes them from
    /// the last synced copy (`base`) instead.
    static func keepingAddress(of favorite: FavoritePlace, from local: [FavoritePlace],
                               base: [FavoritePlace] = []) -> FavoritePlace {
        guard favorite.isAddress == nil,
              let mine = local.first(where: { $0.id == favorite.id }) ?? base.first(where: { $0.id == favorite.id }),
              mine.isAddress == true
        else { return favorite }
        var kept = favorite
        kept.isAddress = mine.isAddress
        kept.address = kept.address ?? mine.address
        return kept
    }

    /// Merges by `id`, in this device's order with the server's new items appended.
    private static func mergeItems<Item: Identifiable & Equatable>(
        local: [Item],
        remote: [Item],
        base: [Item]
    ) -> [Item] where Item.ID: Hashable {
        let baseByID = Dictionary(base.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let remoteByID = Dictionary(remote.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let localIDs = Set(local.map(\.id))
        var merged: [Item] = []

        for item in local {
            if let theirs = remoteByID[item.id] {
                // On both sides: take whichever side actually changed it, preferring ours if both did.
                merged.append(item == baseByID[item.id] ? theirs : item)
            } else if let original = baseByID[item.id], original == item {
                // Was synced, we didn't touch it, and the server no longer has it: deleted elsewhere.
                continue
            } else {
                // Added here, or edited here after being deleted elsewhere.
                merged.append(item)
            }
        }
        for item in remote where !localIDs.contains(item.id) {
            if let original = baseByID[item.id], original == item {
                // Was synced, the server still has it unchanged, and we no longer do: deleted here.
                continue
            }
            merged.append(item)
        }
        return merged
    }
}

enum SyncError: LocalizedError {
    case notConfigured
    case noIdentityToken
    /// The server's copy changed since it was pulled (another device pushed): pull again.
    case conflict
    /// Nobody is signed in, for a request only the signed-in account may make.
    case notSignedIn
    /// The session isn't the account the request was made for (signed out, or into another
    /// account, while it was waiting).
    case accountChanged
    /// Another sign-in, sign-out or deletion is still finishing.
    case busy
    /// The server refused the write's time as too far ahead of its own clock (23514 from the
    /// `sync_snapshots_newest_wins` trigger) even after one retry at the database's own time.
    case clockAhead
    /// The server's `sync_snapshots` has no `version` column yet (supabase/schema.sql), so a
    /// write couldn't be guaranteed to replace only the version it merged with.
    case serverOutdated
    /// `delete-account` refused: Sign in with Apple is linked to the account and no Apple
    /// confirmation came with the request.
    case appleConfirmationNeeded

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            "Kova Maps has no server yet, so there's nothing to sync with."
        case .noIdentityToken:
            "Sign-in didn't return a usable identity token."
        case .conflict:
            "Your places changed on another device at the same time. Try again."
        case .notSignedIn:
            "Sign in to do that."
        case .accountChanged:
            "The account changed while this was in progress. Nothing was done."
        case .busy:
            "Kova Maps is still finishing the last sign-in or sign-out. Try again in a moment."
        case .serverOutdated:
            "Sync is waiting for a Kova server update. Your places are safe on this iPhone."
        case .appleConfirmationNeeded:
            "Sign in with Apple is linked to this account, so Apple has to confirm the deletion. Tap Delete Account again and choose Continue when Apple asks. If Apple doesn't ask, sign out, sign in with Apple, then delete the account."
        case .clockAhead:
            "Your places couldn't sync because this iPhone's clock is ahead. Turn on Set Automatically in Settings → General → Date & Time."
        }
    }
}

/// The shipped default until a real backend exists.
struct UnconfiguredBackend: SyncBackend {
    func pull(for account: Account) async throws -> SyncSnapshot { throw SyncError.notConfigured }
    func push(_ snapshot: SyncSnapshot, for account: Account) async throws -> SyncPushReceipt { throw SyncError.notConfigured }
}
