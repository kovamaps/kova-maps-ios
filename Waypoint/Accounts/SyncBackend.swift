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
    /// Whatever the server currently holds for this account.
    func pull(for account: Account) async throws -> SyncSnapshot
    /// Replaces the server's copy with this one.
    func push(_ snapshot: SyncSnapshot, for account: Account) async throws
}

/// The user data worth carrying between devices. Deliberately just the two local stores — nothing
/// else in the app is user-authored, and route history isn't something to upload by default.
struct SyncSnapshot: Codable, Equatable {
    var favorites: [FavoritePlace]
    var recents: [RecentSearch]
    /// When this snapshot was produced. Informational only — conflicts are resolved by
    /// `merged(local:remote:base:)`, not by comparing timestamps.
    var updatedAt: Date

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
        // A saved address has no subtitle: its full address tells "100 Main St" in two towns apart,
        // as the favourites store does.
        let favorites = mergeItems(local: local.favorites, remote: remote.favorites, base: base.favorites)
            .map { keepingAddress(of: $0, from: local.favorites, base: base.favorites) }
            .uniqued { "\($0.title)\u{1}\($0.subtitle)\u{1}\($0.isAddress == true ? ($0.address ?? "") : "")" }
        // Recents are a most-recent-first list of the last ten, so after merging they're
        // re-deduplicated by place (keeping the newest visit) and re-trimmed.
        let recents = mergeItems(local: local.recents, remote: remote.recents, base: base.recents)
            .sorted { $0.date > $1.date }
            .uniqued { "\($0.title)\u{1}\($0.subtitle)" }
            .prefix(RecentSearchesStore.maxCount)
        return SyncSnapshot(favorites: favorites, recents: Array(recents), updatedAt: Date())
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

private extension Sequence {
    /// Keeps the first element for each key, preserving order.
    func uniqued<Key: Hashable>(by key: (Element) -> Key) -> [Element] {
        var seen = Set<Key>()
        return filter { seen.insert(key($0)).inserted }
    }
}

enum SyncError: LocalizedError {
    case notConfigured
    case noIdentityToken

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            "Kova Maps has no server yet, so there's nothing to sync with."
        case .noIdentityToken:
            "Sign-in didn't return a usable identity token."
        }
    }
}

/// The shipped default until a real backend exists.
struct UnconfiguredBackend: SyncBackend {
    func pull(for account: Account) async throws -> SyncSnapshot { throw SyncError.notConfigured }
    func push(_ snapshot: SyncSnapshot, for account: Account) async throws { throw SyncError.notConfigured }
}
